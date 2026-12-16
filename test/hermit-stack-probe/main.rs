//! Stack faults that the request boundary must NOT recover on Hermit (ADR 0011, Hermit
//! amendment). With the stack-fault hook installed, a fault while no request is armed has to
//! reach the kernel's normal abort path: the task stops, the machine does not reset or hang in a
//! fault loop. `test/hermit-stack.sh` boots this with `env=PROBE=<mode>` and reads the log.

use std::hint::black_box;

use hermit as _;

fn main() {
    let mode = std::env::var("PROBE").unwrap_or_default();
    ambit_roc_abi::request::install_request_stacks(1).expect("install request stacks");
    println!("stack-probe: hook installed, mode={mode}");
    match mode.as_str() {
        // A read of an unmapped page outside any request guard.
        "unmapped" => {
            let address = 0x7f00_0000_0000usize as *const u64;
            // SAFETY: deliberately faults; the kernel must stop this task.
            let value = unsafe { address.read_volatile() };
            println!("stack-probe: survived unmapped read ({value})");
        }
        // Deep recursion on the task's own stack, outside any request.
        "overflow" => println!("stack-probe: survived overflow ({})", recurse(1 << 40)),
        _ => println!("stack-probe: unknown mode"),
    }
}

#[inline(never)]
fn recurse(depth: u64) -> u64 {
    let frame = black_box([depth; 64]);
    if depth == 0 { 0 } else { recurse(depth - 1).wrapping_add(frame[3]) }
}
