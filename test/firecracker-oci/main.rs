//! SPIKE (#233, ADR 0020): the OCI runtime CLI that `containerd-shim-runc-v2` calls when its
//! `BinaryName` points here, booting the container's Hermit guest under Firecracker.
//!
//! This is proof code. ADR 0023 places the real adapter in `ambit-roc`, linked into the app
//! binary, which then dispatches between app mode and these verbs. Here the dispatch is the same,
//! but app mode only says so.
//!
//! The shim calls `create`, `start`, `state`, `kill` and `delete` (with runc's global flags
//! `--root`, `--log`, `--log-format`). Every call is appended to `<root>/punk-microvm-calls.log`.
//! An unknown verb or flag is logged and refused, so gaps show up.
//!
//! `create` starts a supervisor (this binary, `__supervise`) and writes its pid to `--pid-file`.
//! The supervisor becomes the task's process: it waits on `exec.fifo` until `start`, runs
//! Firecracker, copies the guest console to its stdout (the shim's log), and exits with the
//! guest's own status, read from the console as ADR 0020's "guest exit status" amendment says
//! (#234). Firecracker's own exit status (always 1) is never used. A signal from `kill` goes to
//! the supervisor, which stops Firecracker (SIGTERM, then SIGKILL after 5 s) and exits 128 +
//! signal when the guest did not report a status.
//!
//! Host settings come from `punk-microvm.json` next to this binary, never from the image: the
//! tap device for the guest's NIC and its MAC. Firecracker is the `firecracker` file next to
//! this binary. From the bundle it takes the
//! guest (`process.args[0]`), the loader (`/hermit-loader`), both inside the rootfs, and the
//! guest's environment (`process.env`, passed as Hermit `env=` boot arguments).

use serde_json::{Value, json};
use std::fs::{self, OpenOptions};
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const SHUTDOWN: &str = "Unexpected exit reason on vcpu run: Shutdown";
const DEFAULT_ROOT: &str = "/run/punk-microvm";

struct Global {
    root: PathBuf,
    log: Option<PathBuf>,
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().map(String::as_str) == Some("__supervise") {
        let dir = PathBuf::from(args.get(1).cloned().unwrap_or_default());
        std::process::exit(supervise(&dir));
    }
    let mut global = Global {
        root: PathBuf::from(DEFAULT_ROOT),
        log: None,
    };
    let mut rest = args.as_slice();
    // runc's global flags, before the verb.
    while let Some(flag) = rest.first().filter(|a| a.starts_with('-')) {
        let (name, inline) = split_flag(flag);
        let value = |rest: &mut &[String]| -> Option<String> {
            if let Some(v) = inline.clone() {
                *rest = &rest[1..];
                Some(v)
            } else {
                let v = rest.get(1).cloned();
                *rest = &rest[rest.len().min(2)..];
                v
            }
        };
        match name {
            "--root" => global.root = PathBuf::from(value(&mut rest).unwrap_or_default()),
            "--log" => global.log = value(&mut rest).map(PathBuf::from),
            "--log-format" => {
                value(&mut rest);
            }
            "--debug" | "--systemd-cgroup" => rest = &rest[1..],
            "--version" | "-v" => {
                println!("runc version 1.0.0-punk-microvm-spike\nspec: 1.0.2");
                return;
            }
            _ => fail(&global, &args, &format!("unsupported global flag {flag}")),
        }
    }
    trace(&global, &args);
    let Some((verb, verb_args)) = rest.split_first() else {
        println!("punk-microvm: app mode is not part of this spike (#233)");
        std::process::exit(2);
    };
    let result = match verb.as_str() {
        "create" => create(&global, verb_args),
        "start" => start(&global, verb_args),
        "state" => state(&global, verb_args),
        "kill" => kill(&global, verb_args),
        "delete" => delete(&global, verb_args),
        _ => Err(format!("unsupported verb {verb}")),
    };
    if let Err(message) = result {
        fail(&global, &args, &message);
    }
}

fn split_flag(flag: &str) -> (&str, Option<String>) {
    match flag.split_once('=') {
        Some((name, value)) => (name, Some(value.to_owned())),
        None => (flag, None),
    }
}

/// Appends the call to `<root>/punk-microvm-calls.log`, the record of what the shim used.
fn trace(global: &Global, args: &[String]) {
    let _ = fs::create_dir_all(&global.root);
    if let Ok(mut file) = OpenOptions::new()
        .create(true)
        .append(true)
        .open(global.root.join("punk-microvm-calls.log"))
    {
        let _ = writeln!(file, "{}", args.join(" "));
    }
}

/// Refuses: a runc-style JSON error line in `--log` (the shim reads it) and on stderr.
fn fail(global: &Global, args: &[String], message: &str) -> ! {
    trace(global, &[format!("REFUSED ({message}):"), args.join(" ")]);
    if let Some(log) = &global.log
        && let Ok(mut file) = OpenOptions::new().create(true).append(true).open(log)
    {
        let line = json!({"level": "error", "msg": message, "time": rfc3339(SystemTime::now())});
        let _ = writeln!(file, "{line}");
    }
    eprintln!("punk-microvm: {message}");
    std::process::exit(1);
}

fn state_dir(global: &Global, id: &str) -> Result<PathBuf, String> {
    if id.is_empty()
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
        || id.starts_with('.')
    {
        return Err(format!("invalid container id {id:?}"));
    }
    Ok(global.root.join(id))
}

/// A verb's flags, with their values.
type Flags = Vec<(String, Option<String>)>;

/// Splits a verb's arguments into its flags (with values where `with_value` says) and the
/// positional arguments; refuses any flag not listed.
fn parse<'a>(
    args: &'a [String],
    with_value: &[&str],
    without: &[&str],
) -> Result<(Flags, Vec<&'a str>), String> {
    let (mut flags, mut positional) = (Vec::new(), Vec::new());
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if arg.starts_with('-') && positional.is_empty() {
            let (name, inline) = split_flag(arg);
            if with_value.contains(&name) {
                let value = match inline {
                    Some(v) => v,
                    None => {
                        i += 1;
                        args.get(i)
                            .cloned()
                            .ok_or(format!("{name} needs a value"))?
                    }
                };
                flags.push((name.to_owned(), Some(value)));
            } else if without.contains(&name) {
                flags.push((name.to_owned(), None));
            } else {
                return Err(format!("unsupported flag {arg}"));
            }
        } else {
            positional.push(arg.as_str());
        }
        i += 1;
    }
    Ok((flags, positional))
}

fn flag<'a>(flags: &'a [(String, Option<String>)], name: &str) -> Option<&'a str> {
    flags
        .iter()
        .find(|(n, _)| n == name)
        .and_then(|(_, v)| v.as_deref())
}

fn create(global: &Global, args: &[String]) -> Result<(), String> {
    let (flags, positional) = parse(
        args,
        &[
            "--bundle",
            "-b",
            "--pid-file",
            "--console-socket",
            "--preserve-fds",
        ],
        &["--no-pivot", "--no-new-keyring"],
    )?;
    if flag(&flags, "--console-socket").is_some() {
        return Err("a terminal (--console-socket) is not supported".into());
    }
    if flag(&flags, "--preserve-fds").is_some_and(|n| n != "0") {
        return Err("--preserve-fds is not supported".into());
    }
    let [id] = positional[..] else {
        return Err("create takes one container id".into());
    };
    let bundle = PathBuf::from(
        flag(&flags, "--bundle")
            .or(flag(&flags, "-b"))
            .unwrap_or("."),
    );
    let bundle = bundle
        .canonicalize()
        .map_err(|e| format!("bundle {}: {e}", bundle.display()))?;
    let dir = state_dir(global, id)?;
    if dir.exists() {
        return Err(format!("container with id {id} already exists"));
    }
    // Check the bundle now, so a bad image fails `create`, not the task.
    let machine = machine_config(&bundle)?;
    fs::create_dir_all(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    fs::write(dir.join("firecracker.json"), machine.to_string()).map_err(|e| e.to_string())?;
    let fifo = dir.join("exec.fifo");
    let c_fifo = std::ffi::CString::new(fifo.as_os_str().as_encoded_bytes()).unwrap();
    // SAFETY: a valid NUL-terminated path.
    if unsafe { libc::mkfifo(c_fifo.as_ptr(), 0o600) } != 0 {
        return Err(format!("mkfifo: {}", std::io::Error::last_os_error()));
    }
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let child = Command::new(exe)
        .arg("__supervise")
        .arg(&dir)
        .stdin(Stdio::null())
        .spawn()
        .map_err(|e| format!("supervisor: {e}"))?;
    let pid = child.id();
    // The supervisor outlives `create`: the shim (a subreaper) adopts and reaps it.
    std::mem::forget(child);
    let record = json!({
        "id": id,
        "pid": pid,
        "bundle": bundle,
        "rootfs": rootfs(&bundle)?,
        "created": rfc3339(SystemTime::now()),
    });
    fs::write(dir.join("state.json"), record.to_string()).map_err(|e| e.to_string())?;
    if let Some(pid_file) = flag(&flags, "--pid-file") {
        let tmp = format!("{pid_file}.tmp");
        fs::write(&tmp, pid.to_string()).map_err(|e| e.to_string())?;
        fs::rename(&tmp, pid_file).map_err(|e| e.to_string())?;
    }
    Ok(())
}

fn rootfs(bundle: &Path) -> Result<PathBuf, String> {
    let spec = read_json(&bundle.join("config.json"))?;
    let root = spec["root"]["path"].as_str().unwrap_or("rootfs");
    let root = bundle.join(root);
    root.canonicalize()
        .map_err(|e| format!("rootfs {}: {e}", root.display()))
}

/// A file of the image: an absolute path inside the rootfs that stays inside it.
fn in_rootfs(rootfs: &Path, path: &str) -> Result<PathBuf, String> {
    let rel = path
        .strip_prefix('/')
        .ok_or(format!("{path}: not an absolute path"))?;
    let full = rootfs
        .join(rel)
        .canonicalize()
        .map_err(|e| format!("{path}: {e}"))?;
    if !full.starts_with(rootfs) {
        return Err(format!("{path}: leaves the rootfs"));
    }
    Ok(full)
}

fn machine_config(bundle: &Path) -> Result<Value, String> {
    let spec = read_json(&bundle.join("config.json"))?;
    let rootfs = rootfs(bundle)?;
    let process = &spec["process"];
    if process["terminal"].as_bool() == Some(true) {
        return Err("process.terminal is not supported".into());
    }
    let guest_path = process["args"][0].as_str().ok_or("process.args is empty")?;
    let guest = in_rootfs(&rootfs, guest_path)?;
    let loader = in_rootfs(&rootfs, "/hermit-loader")?;
    // SPIKE: every env entry becomes a Hermit `env=` boot argument, which lands in
    // firecracker.json and can reach the guest kernel's log. Fine for the test guests; the
    // adapter must send secrets through MMDS v2 instead (ADR 0026; ADR 0020, open point 5).
    let mut boot_args = Vec::new();
    for entry in process["env"].as_array().into_iter().flatten() {
        let entry = entry.as_str().unwrap_or_default();
        let key = entry.split('=').next().unwrap_or_default();
        if matches!(key, "PATH" | "HOSTNAME" | "TERM" | "HOME") {
            continue;
        }
        if entry.is_empty()
            || !entry.contains('=')
            || entry
                .chars()
                .any(|c| c.is_whitespace() || c == '"' || c == '\'')
        {
            return Err(format!(
                "environment entry {key:?} can't be a Hermit boot argument"
            ));
        }
        boot_args.push(format!("env={entry}"));
    }
    let mut machine = json!({
        "boot-source": {
            "kernel_image_path": loader,
            "initrd_path": guest,
            "boot_args": boot_args.join(" "),
        },
        "drives": [],
        "machine-config": {"vcpu_count": 1, "mem_size_mib": 256, "smt": false},
    });
    let host = host_settings()?;
    if let Some(tap) = host["tap"].as_str() {
        let mut iface = json!({"iface_id": "eth0", "host_dev_name": tap});
        if let Some(mac) = host["mac"].as_str() {
            iface["guest_mac"] = json!(mac);
        }
        machine["network-interfaces"] = json!([iface]);
    }
    Ok(machine)
}

/// The host's own settings, from `punk-microvm.json` next to this binary (never from the
/// image): `tap`, the tap device for the guest's NIC, and `mac`, its MAC address. Without the
/// file the guest gets no NIC.
fn host_settings() -> Result<Value, String> {
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let path = exe.with_file_name("punk-microvm.json");
    if path.exists() {
        read_json(&path)
    } else {
        Ok(json!({}))
    }
}

fn read_json(path: &Path) -> Result<Value, String> {
    let text = fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
    serde_json::from_str(&text).map_err(|e| format!("{}: {e}", path.display()))
}

fn one_id<'a>(positional: &[&'a str], verb: &str) -> Result<&'a str, String> {
    match positional {
        [id, ..] => Ok(id),
        [] => Err(format!("{verb} needs a container id")),
    }
}

fn start(global: &Global, args: &[String]) -> Result<(), String> {
    let (_, positional) = parse(args, &[], &[])?;
    let dir = state_dir(global, one_id(&positional, "start")?)?;
    let fifo = dir.join("exec.fifo");
    if !fifo.exists() {
        return Err("cannot start a container that has stopped or already started".into());
    }
    // Opening the read end releases the supervisor, which is blocked opening the write end.
    let mut file = fs::File::open(&fifo).map_err(|e| format!("exec.fifo: {e}"))?;
    let mut byte = [0u8; 1];
    file.read_exact(&mut byte)
        .map_err(|e| format!("exec.fifo: {e}"))?;
    Ok(())
}

/// created (waiting for `start`), running, or stopped (also when only a zombie is left).
fn status(dir: &Path, pid: i32) -> &'static str {
    let stat = fs::read_to_string(format!("/proc/{pid}/stat")).unwrap_or_default();
    let alive = stat
        .rsplit_once(") ")
        .and_then(|(_, rest)| rest.chars().next())
        .is_some_and(|state| state != 'Z' && state != 'X');
    match (alive, dir.join("exec.fifo").exists()) {
        (false, _) => "stopped",
        (true, true) => "created",
        (true, false) => "running",
    }
}

fn load(global: &Global, id: &str) -> Result<(PathBuf, Value, i32), String> {
    let dir = state_dir(global, id)?;
    let record =
        read_json(&dir.join("state.json")).map_err(|_| format!("container {id} does not exist"))?;
    let pid = record["pid"].as_i64().unwrap_or(0) as i32;
    Ok((dir, record, pid))
}

fn state(global: &Global, args: &[String]) -> Result<(), String> {
    let (_, positional) = parse(args, &[], &[])?;
    let id = one_id(&positional, "state")?;
    let (dir, record, pid) = load(global, id)?;
    let status = status(&dir, pid);
    let out = json!({
        "ociVersion": "1.0.2",
        "id": id,
        "pid": if status == "stopped" { 0 } else { pid },
        "status": status,
        "bundle": record["bundle"],
        "rootfs": record["rootfs"],
        "created": record["created"],
        "owner": "",
        "annotations": {},
    });
    println!("{}", serde_json::to_string_pretty(&out).unwrap());
    Ok(())
}

fn signal_number(name: &str) -> Result<i32, String> {
    if let Ok(n) = name.parse::<i32>() {
        return Ok(n);
    }
    let name = name.strip_prefix("SIG").unwrap_or(name);
    Ok(match name {
        "TERM" => libc::SIGTERM,
        "KILL" => libc::SIGKILL,
        "INT" => libc::SIGINT,
        "HUP" => libc::SIGHUP,
        "QUIT" => libc::SIGQUIT,
        "USR1" => libc::SIGUSR1,
        "USR2" => libc::SIGUSR2,
        _ => return Err(format!("unsupported signal {name}")),
    })
}

fn kill(global: &Global, args: &[String]) -> Result<(), String> {
    // `--all` is the same as a plain kill: the task has one process, the supervisor.
    let (_, positional) = parse(args, &[], &["--all", "-a"])?;
    let id = one_id(&positional, "kill")?;
    let signal = signal_number(positional.get(1).copied().unwrap_or("SIGTERM"))?;
    let (dir, _, pid) = load(global, id)?;
    if status(&dir, pid) == "stopped" {
        return Err("container not running".into());
    }
    // SAFETY: plain kill(2).
    if unsafe { libc::kill(pid, signal) } != 0 {
        return Err(format!("kill: {}", std::io::Error::last_os_error()));
    }
    Ok(())
}

fn delete(global: &Global, args: &[String]) -> Result<(), String> {
    let (flags, positional) = parse(args, &[], &["--force", "-f"])?;
    let id = one_id(&positional, "delete")?;
    let (dir, _, pid) = load(global, id)?;
    let force = !flags.is_empty();
    match status(&dir, pid) {
        "stopped" => {}
        "created" | "running" if force => {
            // SAFETY: plain kill(2); the supervisor's Firecracker dies with it (PDEATHSIG).
            unsafe { libc::kill(pid, libc::SIGKILL) };
        }
        other => {
            return Err(format!(
                "cannot delete container {id} that is {other}: use --force"
            ));
        }
    }
    fs::remove_dir_all(&dir).map_err(|e| format!("{}: {e}", dir.display()))
}

static SIGNAL: AtomicI32 = AtomicI32::new(0);

extern "C" fn on_signal(signal: libc::c_int) {
    SIGNAL.store(signal, Ordering::SeqCst);
}

/// What the console says about the guest's exit (ADR 0020, #234), read as it streams.
#[derive(Default)]
struct Console {
    partial: Vec<u8>,
    reports: u32,
    last_report: Option<i64>,
    last_line_is_report: bool,
    wrote: bool,
}

impl Console {
    fn feed(&mut self, bytes: &[u8]) {
        for &b in bytes {
            if b == b'\n' {
                let line = String::from_utf8_lossy(&self.partial)
                    .trim_end_matches('\r')
                    .to_owned();
                self.partial.clear();
                self.line(&line);
            } else {
                self.partial.push(b);
            }
        }
    }

    fn line(&mut self, line: &str) {
        if line.trim().is_empty() {
            return;
        }
        self.wrote = true;
        let report = line
            .strip_prefix("exit status ")
            .filter(|n| {
                let digits = n.strip_prefix('-').unwrap_or(n);
                !digits.is_empty()
                    && digits.len() <= 10
                    && digits.bytes().all(|b| b.is_ascii_digit())
            })
            .and_then(|n| n.parse::<i64>().ok());
        self.last_line_is_report = report.is_some();
        if report.is_some() {
            self.reports += 1;
            self.last_report = report;
        }
    }

    fn finish(&mut self) {
        if !self.partial.is_empty() {
            let rest = std::mem::take(&mut self.partial);
            self.feed(&rest);
            self.feed(b"\n");
        }
    }

    /// The guest's status when the report is valid (fail closed otherwise).
    fn status(&self, firecracker_log: &str) -> Option<i64> {
        (firecracker_log.contains(SHUTDOWN) && self.reports == 1 && self.last_line_is_report)
            .then_some(self.last_report)
            .flatten()
    }
}

fn supervise(dir: &Path) -> i32 {
    // Wait for `start`: opening the FIFO's write end blocks until it opens the read end.
    let fifo = dir.join("exec.fifo");
    match OpenOptions::new()
        .write(true)
        .custom_flags(libc::O_CLOEXEC)
        .open(&fifo)
    {
        Ok(mut file) => {
            let _ = fs::remove_file(&fifo);
            let _ = file.write_all(b"0");
        }
        Err(e) => {
            eprintln!("punk-microvm: exec.fifo: {e}");
            return 1;
        }
    }
    for signal in [
        libc::SIGTERM,
        libc::SIGINT,
        libc::SIGHUP,
        libc::SIGQUIT,
        libc::SIGUSR1,
        libc::SIGUSR2,
    ] {
        // SAFETY: the handler only stores into an atomic.
        unsafe { libc::signal(signal, on_signal as *const () as libc::sighandler_t) };
    }
    let firecracker = std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(|d| d.join("firecracker")))
        .unwrap_or_default();
    let log = dir.join("firecracker.log");
    let _ = fs::write(&log, "");
    let mut command = Command::new(&firecracker);
    command
        .args(["--no-api", "--config-file"])
        .arg(dir.join("firecracker.json"))
        .arg("--log-path")
        .arg(&log)
        .args(["--level", "Info"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped());
    // SAFETY: prctl in the child before exec; Firecracker dies with the supervisor.
    unsafe {
        command.pre_exec(|| {
            libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);
            Ok(())
        });
    }
    let mut vm = match command.spawn() {
        Ok(vm) => vm,
        Err(e) => {
            eprintln!("punk-microvm: {}: {e}", firecracker.display());
            return 1;
        }
    };
    eprintln!("punk-microvm: Firecracker started, pid {}", vm.id());
    let console = Arc::new(Mutex::new(Console::default()));
    let reader = {
        let console = Arc::clone(&console);
        let mut serial = BufReader::new(vm.stdout.take().unwrap());
        std::thread::spawn(move || {
            let mut out = std::io::stdout();
            loop {
                let chunk = match serial.fill_buf() {
                    Ok([]) | Err(_) => break,
                    Ok(chunk) => chunk.to_vec(),
                };
                serial.consume(chunk.len());
                let _ = out.write_all(&chunk);
                let _ = out.flush();
                console.lock().unwrap().feed(&chunk);
            }
        })
    };
    let mut stopping: Option<(i32, Instant)> = None;
    let vm_status = loop {
        if let Ok(Some(status)) = vm.try_wait() {
            break status;
        }
        let signal = SIGNAL.swap(0, Ordering::SeqCst);
        if signal != 0 && stopping.is_none() {
            eprintln!("punk-microvm: signal {signal}: stopping the microVM");
            // SAFETY: plain kill(2) on our child.
            unsafe { libc::kill(vm.id() as i32, libc::SIGTERM) };
            stopping = Some((signal, Instant::now()));
        }
        if let Some((_, since)) = stopping
            && since.elapsed() > Duration::from_secs(5)
        {
            let _ = vm.kill();
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    let _ = reader.join();
    let mut console = console.lock().unwrap();
    console.finish();
    let log_text = fs::read_to_string(&log).unwrap_or_default();
    let (verdict, status) = match (console.status(&log_text), stopping) {
        (Some(guest), _) => (
            json!({"kind": "exit", "guest_status": guest}),
            guest.rem_euclid(256) as i32,
        ),
        (None, Some((signal, _))) => (json!({"kind": "stopped", "signal": signal}), 128 + signal),
        (None, None) if console.wrote || log_text.contains(SHUTDOWN) => {
            (json!({"kind": "guest-failed"}), 1)
        }
        (None, None) => (json!({"kind": "vmm-failed"}), 1),
    };
    let mut verdict = verdict;
    verdict["status"] = json!(status);
    verdict["firecracker_status"] = json!(vm_status.code());
    let _ = fs::write(dir.join("verdict.json"), verdict.to_string());
    eprintln!("punk-microvm: {verdict}");
    status
}

/// `time` as RFC 3339 in UTC, to the second.
fn rfc3339(time: SystemTime) -> String {
    let secs = time.duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs()) as i64;
    let (days, rem) = (secs.div_euclid(86_400), secs.rem_euclid(86_400));
    // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
        rem / 3600,
        rem % 3600 / 60,
        rem % 60
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn console(text: &str) -> Console {
        let mut c = Console::default();
        c.feed(text.as_bytes());
        c.finish();
        c
    }

    const FC: &str = "x [fc_vcpu 0] Unexpected exit reason on vcpu run: Shutdown\n";

    #[test]
    fn the_console_report_counts_only_when_valid() {
        assert_eq!(console("ready\r\nexit status 3\r\n").status(FC), Some(3));
        assert_eq!(console("exit status -1\n").status(FC), Some(-1));
        assert_eq!(console("exit status 0\n").status(""), None);
        assert_eq!(console("exit status 0\nexit status 1\n").status(FC), None);
        assert_eq!(console("exit status 0\nlate\n").status(FC), None);
        assert_eq!(console("INFO exit status 0\n").status(FC), None);
        assert_eq!(console("exit status 0").status(FC), Some(0));
        assert!(!console("").wrote);
    }

    #[test]
    fn rfc3339_formats_utc() {
        assert_eq!(rfc3339(UNIX_EPOCH), "1970-01-01T00:00:00Z");
        assert_eq!(
            rfc3339(UNIX_EPOCH + Duration::from_secs(1_765_929_600 + 3_723)),
            "2025-12-17T01:02:03Z"
        );
    }

    #[test]
    fn flags_outside_the_list_are_refused() {
        let args: Vec<String> = ["--bundle", "/b", "--pid-file=/p", "id"]
            .map(String::from)
            .to_vec();
        let (flags, positional) = parse(&args, &["--bundle", "--pid-file"], &[]).unwrap();
        assert_eq!(flag(&flags, "--bundle"), Some("/b"));
        assert_eq!(flag(&flags, "--pid-file"), Some("/p"));
        assert_eq!(positional, ["id"]);
        let bad: Vec<String> = ["--detach", "id"].map(String::from).to_vec();
        assert!(parse(&bad, &[], &[]).is_err());
    }
}
