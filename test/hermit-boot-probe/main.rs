use hermit as _;

// PROBE (from the boot arguments, `env=PROBE=...`) selects how the guest ends,
// for the Firecracker exit-status check (#234, ADR 0020). Without it the
// probe prints its readiness marker and returns 0, as in the boot spike.
fn main() {
    let mode = std::env::var("PROBE").unwrap_or_default();
    println!("punk-hermit-ready");
    match mode.as_str() {
        "" => {}
        "exit-3" => {
            println!("boot-probe: mode=exit-3");
            std::process::exit(3);
        }
        "panic" => {
            println!("boot-probe: mode=panic");
            panic!("boot-probe panics on purpose");
        }
        other => {
            println!("boot-probe: unknown mode {other}");
            std::process::exit(2);
        }
    }
}
