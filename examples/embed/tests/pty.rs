//! PTY checks that `ambit_tui_native::run` restores the terminal on normal quit, across a
//! save-and-restart cycle, and on a panic inside a host command handler.

#![cfg(unix)]

use std::path::PathBuf;
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};

use embed_demo::{FileSettings, save_settings_atomic};

fn temp_dir(name: &str) -> PathBuf {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let n = NEXT.fetch_add(1, Ordering::Relaxed);
    let dir =
        std::env::temp_dir().join(format!("punk-embed-pty-{name}-{}-{n}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn run_pty_script(script: &str, args: &[&str]) -> String {
    let bin = env!("CARGO_BIN_EXE_embed-demo");
    let output = Command::new("python3")
        .arg("-c")
        .arg(script)
        .arg(bin)
        .args(args)
        .output()
        .expect("run python3 PTY harness");
    let stdout = String::from_utf8_lossy(&output.stdout).into_owned();
    let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
    assert!(
        output.status.success(),
        "PTY check failed ({}):\nstdout:\n{stdout}\nstderr:\n{stderr}",
        output.status
    );
    stdout
}

#[test]
fn pty_restores_terminal_on_quit_restart_and_handler_panic() {
    let root = temp_dir("all");
    let settings = root.join("settings.json");
    let workspace = root.join("work");
    std::fs::create_dir_all(&workspace).unwrap();
    save_settings_atomic(
        &settings,
        &FileSettings {
            greeting: "Before".to_string(),
            workspace,
        },
    )
    .unwrap();

    let script = r#"
import fcntl, os, pty, select, struct, subprocess, sys, termios, time

def run_case(mode, binary, settings_path):
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
    attrs_before = termios.tcgetattr(slave)
    assert (attrs_before[3] & termios.ICANON) and (attrs_before[3] & termios.ECHO)

    cmd = [binary, "--settings", settings_path]
    env = os.environ.copy()
    if mode == "panic":
        env["EMBED_DEMO_TEST_PANIC"] = "1"
    else:
        env.pop("EMBED_DEMO_TEST_PANIC", None)

    proc = subprocess.Popen(
        cmd,
        env=env,
        stdin=slave,
        stdout=slave,
        stderr=slave,
        close_fds=True,
        start_new_session=True,
    )

    chunks = []
    sent_restart = False
    sent_quit = False
    deadline = time.monotonic() + 15.0

    try:
        while proc.poll() is None and time.monotonic() < deadline:
            r, _, _ = select.select([master], [], [], 0.05)
            if r:
                try:
                    data = os.read(master, 65536)
                except OSError:
                    break
                if not data:
                    break
                chunks.append(data)
            text = b"".join(chunks)
            if mode == "quit" and not sent_quit and b"Before" in text:
                os.write(master, b"q")
                sent_quit = True
            elif mode == "restart":
                if not sent_restart and b"Before" in text:
                    os.write(master, b"s!\r")
                    sent_restart = True
                elif (
                    sent_restart
                    and not sent_quit
                    and text.count(b"\x1b[?1049h") >= 2
                    and b"Before!" in text
                ):
                    os.write(master, b"q")
                    sent_quit = True
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
            raise AssertionError(f"{mode}: process timed out; output={b''.join(chunks)!r}")
        # Drain remaining PTY output.
        while True:
            r, _, _ = select.select([master], [], [], 0.1)
            if not r:
                break
            try:
                data = os.read(master, 65536)
            except OSError:
                break
            if not data:
                break
            chunks.append(data)

        attrs_after = termios.tcgetattr(slave)
        output = b"".join(chunks)
        assert attrs_after[3] & termios.ICANON, f"{mode}: ICANON not restored: {attrs_after[3]}"
        assert attrs_after[3] & termios.ECHO, f"{mode}: ECHO not restored: {attrs_after[3]}"
        leave_alt = output.count(b"\x1b[?1049l")
        disable_paste = output.count(b"\x1b[?2004l")
        show_cursor = output.count(b"\x1b[?25h")
        expected_runs = 2 if mode == "restart" else 1
        assert leave_alt >= expected_runs, f"{mode}: expected >= {expected_runs} LeaveAlternateScreen, got {leave_alt}"
        assert disable_paste >= expected_runs, f"{mode}: expected >= {expected_runs} DisableBracketedPaste, got {disable_paste}"
        assert show_cursor >= expected_runs, f"{mode}: expected >= {expected_runs} Show cursor, got {show_cursor}"
        if mode == "panic":
            assert proc.returncode != 0, f"panic: expected non-zero exit, got {proc.returncode}"
        else:
            assert proc.returncode == 0, f"{mode}: expected exit 0, got {proc.returncode}; output={output!r}"
        print(f"{mode}: ok (rc={proc.returncode}, leave_alt={leave_alt})")
    finally:
        os.close(master)
        os.close(slave)

binary = sys.argv[1]
settings_path = sys.argv[2]
run_case("quit", binary, settings_path)
run_case("restart", binary, settings_path)
run_case("panic", binary, settings_path)
"#;

    let out = run_pty_script(script, &[settings.to_str().unwrap()]);
    assert!(out.contains("quit: ok"), "{out}");
    assert!(out.contains("restart: ok"), "{out}");
    assert!(out.contains("panic: ok"), "{out}");

    let _ = std::fs::remove_dir_all(&root);
}
