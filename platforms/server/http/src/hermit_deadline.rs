//! Hermit's connect ignores O_NONBLOCK and socket timeout options are absent.
//! Socket Drop also awaits the peer, even with O_NONBLOCK. Keep at most one
//! unfinished exchange (including cleanup) per Client, shared by clones. A
//! timed-out kernel call cannot be cancelled; it must finish before another
//! starts. No thread is created until an authorized request actually connects.
use super::{Duration, HttpError, Instant, io, remaining_timeout};
use std::sync::mpsc::{self, Receiver, TryRecvError};

pub(super) struct Pending<T> {
    active: Option<Receiver<Result<T, HttpError>>>,
}
impl<T> Default for Pending<T> {
    fn default() -> Self {
        Self { active: None }
    }
}
impl<T: Send + 'static> Pending<T> {
    pub(super) fn run(
        &mut self,
        deadline: Instant,
        operation: impl FnOnce() -> Result<T, HttpError> + Send + 'static,
    ) -> Result<T, HttpError> {
        if let Some(previous) = self.active.take() {
            match previous.try_recv() {
                Err(TryRecvError::Empty) => {
                    self.active = Some(previous);
                    return Err(HttpError::new(
                        "timeout",
                        "outbound HTTP exchange is still pending",
                    ));
                }
                // Dispose of any late response before starting new work.
                Ok(_) | Err(TryRecvError::Disconnected) => {}
            }
        }
        remaining_timeout(deadline)?;
        let (sender, receiver) = mpsc::sync_channel(1);
        std::thread::Builder::new()
            .name("punk-http-exchange".into())
            .spawn(move || {
                let _ = sender.send(operation());
            })
            .map_err(|_| HttpError::new("network", "HTTP exchange worker could not start"))?;
        // Thread creation/scheduling consumes the same absolute budget.
        let remaining = match remaining_timeout(deadline) {
            Ok(remaining) => remaining,
            Err(error) => {
                self.active = Some(receiver);
                return Err(error);
            }
        };
        match receiver.recv_timeout(remaining) {
            Ok(result) => result,
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                Err(HttpError::new("network", "HTTP exchange worker stopped"))
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {
                self.active = Some(receiver);
                Err(HttpError::new(
                    "timeout",
                    "outbound HTTP exchange timed out",
                ))
            }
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
        let mut pending = Pending::default();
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
                    .run(Instant::now() + Duration::from_secs(1), || {
                        panic!("a still-pending kernel call must prevent another helper")
                    })
                    .unwrap_err()
                    .code,
                "timeout"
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
                .run(Instant::now(), || panic!("expired work must not start"))
                .unwrap_err()
                .code,
            "timeout"
        );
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
        let mut pending = Pending::default();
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
