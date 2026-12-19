use hermit as _;

// PROBE (from the boot arguments, `env=PROBE=...`) selects how the guest ends,
// for the Firecracker exit-status check (#234, ADR 0020). Without it the
// probe prints its readiness marker and returns 0, as in the boot spike.
// The microVM runtime passes no such variable (only PORT reaches the boot
// arguments), so its checks build one probe per mode with PROBE_MODE set at
// compile time instead.
fn main() {
    let mode = option_env!("PROBE_MODE")
        .map(str::to_owned)
        .unwrap_or_else(|| std::env::var("PROBE").unwrap_or_default());
    println!("punk-hermit-ready");
    match mode.as_str() {
        "" => {}
        "exit-0" => println!("boot-probe: mode=exit-0"),
        "exit-3" => {
            println!("boot-probe: mode=exit-3");
            std::process::exit(3);
        }
        "panic" => {
            println!("boot-probe: mode=panic");
            panic!("boot-probe panics on purpose");
        }
        "wait" => {
            // Ignores the runtime's shutdown line: only a second signal stops it.
            println!("boot-probe: mode=wait");
            loop {
                std::thread::sleep(std::time::Duration::from_secs(1));
            }
        }
        other => {
            println!("boot-probe: unknown mode {other}");
            std::process::exit(2);
        }
    }
}
