//! Hermit connect and socket Drop can wait in the kernel despite O_NONBLOCK.
//! Each clone shares a fixed-capacity pool. A permit stays with an unfinished
//! exchange, including cleanup, even after its caller times out or drops.
use super::{Duration, HttpError, Instant, io, remaining_timeout};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
    mpsc,
};

pub(super) const APP_EXCHANGES: usize = 8;

#[derive(Clone)]
pub(super) struct Pool(Arc<State>);
struct State {
    active: AtomicUsize,
    limit: usize,
}
struct Permit(Arc<State>);
impl Drop for Permit {
    fn drop(&mut self) {
        self.0.active.fetch_sub(1, Ordering::Release);
    }
}
impl Pool {
    pub(super) fn new(limit: usize) -> Self {
        assert!(limit > 0);
        Self(Arc::new(State {
            active: AtomicUsize::new(0),
            limit,
        }))
    }
    pub(super) fn run<T: Send + 'static>(
        &self,
        deadline: Instant,
        operation: impl FnOnce() -> Result<T, HttpError> + Send + 'static,
    ) -> Result<T, HttpError> {
        remaining_timeout(deadline)?;
        self.0
            .active
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |active| {
                (active < self.0.limit).then_some(active + 1)
            })
            .map_err(|_| HttpError::new("busy", "outbound HTTP exchange capacity exhausted"))?;
        let permit = Permit(Arc::clone(&self.0));
        let (sender, receiver) = mpsc::sync_channel(1);
        std::thread::Builder::new()
            .name("punk-http-exchange".into())
            .spawn(move || {
                let result = operation();
                // Transfer the permit with the result, only after socket Drop.
                // A timed-out/dropped receiver disposes of both here. A live
                // receiver releases capacity before returning to its caller.
                let _ = sender.send((result, permit));
            })
            .map_err(|_| HttpError::new("network", "HTTP exchange worker could not start"))?;
        // Thread creation/scheduling consumes the same absolute budget.
        match receiver.recv_timeout(remaining_timeout(deadline)?) {
            Ok((result, _permit)) => result,
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                Err(HttpError::new("network", "HTTP exchange worker stopped"))
            }
            Err(mpsc::RecvTimeoutError::Timeout) => Err(HttpError::new(
                "timeout",
                "outbound HTTP exchange timed out",
            )),
        }
    }
}

/// The connected socket must already be nonblocking. Includes TLS reads/writes
/// because rustls uses the same DeadlineStream. Retries never extend deadline.
pub(super) fn poll_io<T>(
    deadline: Instant,
    mut operation: impl FnMut() -> io::Result<T>,
) -> io::Result<T> {
    loop {
        let remaining = deadline
            .checked_duration_since(Instant::now())
            .filter(|t| !t.is_zero())
            .ok_or_else(|| {
                io::Error::new(io::ErrorKind::TimedOut, "outbound HTTP request timed out")
            })?;
        match operation() {
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                // Up to ~1000 wakes/s per stalled exchange. Keep pool sizes
                // small; increasing them also increases polling work.
                std::thread::sleep(remaining.min(Duration::from_millis(1)))
            }
            result => return result,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        io::{Read, Write},
        net::{TcpListener, TcpStream},
        thread,
    };

    #[test]
    fn timed_out_exchange_does_not_spawn_again_until_the_old_call_finishes() {
        let pending = Pool::new(1);
        let (release, blocked) = mpsc::channel();
        let error = pending
            .run(Instant::now() + Duration::from_millis(20), move || {
                blocked.recv().unwrap();
                Ok(41)
            })
            .unwrap_err();
        assert_eq!(error.code, "timeout");
        for _ in 0..50 {
            assert_eq!(
                pending
                    .run::<()>(Instant::now() + Duration::from_secs(1), || {
                        panic!("a still-pending kernel call must prevent another helper")
                    })
                    .unwrap_err()
                    .code,
                "busy"
            );
        }
        release.send(()).unwrap();
        let deadline = Instant::now() + Duration::from_secs(1);
        loop {
            match pending.run(deadline, || Ok(42)) {
                Ok(result) => {
                    assert_eq!(result, 42);
                    break;
                }
                Err(_) if Instant::now() < deadline => thread::yield_now(),
                Err(error) => panic!("helper did not recover: {}", error.code),
            }
        }
        assert_eq!(
            pending
                .run::<()>(Instant::now(), || panic!("expired work must not start"))
                .unwrap_err()
                .code,
            "timeout"
        );
    }

    #[test]
    fn concurrent_exchanges_share_capacity_across_clones_and_recover_one_slot() {
        let pool = Pool::new(APP_EXCHANGES);
        let (ready, started) = mpsc::channel();
        let mut callers = Vec::new();
        let mut releases = Vec::new();
        for number in 0..APP_EXCHANGES {
            let clone = pool.clone();
            let ready = ready.clone();
            let (release, blocked) = mpsc::channel();
            releases.push(release);
            callers.push(thread::spawn(move || {
                clone
                    .run(Instant::now() + Duration::from_secs(5), move || {
                        ready.send(()).unwrap();
                        blocked.recv().unwrap();
                        Ok(number)
                    })
                    .unwrap()
            }));
        }
        for _ in 0..APP_EXCHANGES {
            started.recv_timeout(Duration::from_secs(2)).unwrap();
        }
        assert_eq!(
            pool.clone()
                .run::<()>(Instant::now() + Duration::from_secs(1), || {
                    panic!("a full pool must not start more work")
                })
                .unwrap_err()
                .code,
            "busy"
        );
        releases.remove(0).send(()).unwrap();
        assert_eq!(callers.remove(0).join().unwrap(), 0);
        assert_eq!(
            pool.run(Instant::now() + Duration::from_secs(1), || Ok(99))
                .unwrap(),
            99
        );
        for release in releases {
            release.send(()).unwrap();
        }
        for caller in callers {
            caller.join().unwrap();
        }
    }

    #[test]
    fn dropping_the_owner_does_not_wait_for_socket_cleanup() {
        struct SocketCleanup(mpsc::Receiver<()>, mpsc::Sender<()>);
        impl Drop for SocketCleanup {
            fn drop(&mut self) {
                self.0.recv().unwrap();
                self.1.send(()).unwrap();
            }
        }
        let (release, blocked) = mpsc::channel();
        let (done, finished) = mpsc::channel();
        let pending = Pool::new(1);
        let error = pending
            .run(Instant::now() + Duration::from_millis(20), move || {
                let _socket = SocketCleanup(blocked, done);
                // Success cannot escape the helper before its socket is dropped.
                Ok(())
            })
            .unwrap_err();
        assert_eq!(error.code, "timeout");
        let start = Instant::now();
        drop(pending);
        assert!(start.elapsed() < Duration::from_secs(1));
        assert!(finished.try_recv().is_err());
        release.send(()).unwrap();
        finished.recv_timeout(Duration::from_secs(2)).unwrap();
    }

    #[test]
    fn nonblocking_reads_share_one_deadline_across_phases() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let (release, blocked) = mpsc::channel();
        let (ready, written) = mpsc::channel();
        let server = thread::spawn(move || {
            let (mut socket, _) = listener.accept().unwrap();
            socket.write_all(b"x").unwrap();
            ready.send(()).unwrap();
            blocked.recv().unwrap();
        });
        let mut socket = TcpStream::connect(address).unwrap();
        socket.set_nonblocking(true).unwrap();
        written.recv_timeout(Duration::from_secs(2)).unwrap();
        let deadline = Instant::now() + Duration::from_millis(250);
        let mut byte = [0];
        assert_eq!(poll_io(deadline, || socket.read(&mut byte)).unwrap(), 1);
        let error = poll_io(deadline, || socket.read(&mut byte)).unwrap_err();
        release.send(()).unwrap();
        server.join().unwrap();
        assert_eq!(byte, *b"x");
        assert_eq!(error.kind(), io::ErrorKind::TimedOut);
        assert!(Instant::now() >= deadline);
    }
}
