platform ""
    requires {
        main! : List(Str) => {}
    }
    exposes [Stdout, Stderr, Stdin, File, Env, Clock, Random]
    packages {}
    provides { "roc_main": main_for_host! }
    hosted {
        "roc_clock_elapsed": Clock.elapsed!,
        "roc_clock_now": Clock.now!,
        "roc_env_get": Env.get_host!,
        "roc_file_read": File.read!,
        "roc_file_write": File.write!,
        "roc_random_u64": Random.u64!,
        "roc_stderr_line": Stderr.line!,
        "roc_stdin_line": Stdin.line!,
        "roc_stdin_read_all": Stdin.read_all!,
        "roc_stdout_line": Stdout.line!,
        "roc_stdout_write": Stdout.write!,
    }
    targets: {
        inputs_dir: "targets/",
        x64mac: { inputs: ["libhost.a", app] },
        arm64mac: { inputs: ["libhost.a", app] },
        x64musl: { inputs: ["rcrt1.o", "libhost.a", app, "libunwind.a", "libc.a"] },
        arm64musl: { inputs: ["rcrt1.o", "libhost.a", app, "libunwind.a", "libc.a"] },
        x64v1elf: { inputs: [app], output: Archive },
    }

import Clock
import Env
import File
import Random
import Stdout
import Stderr
import Stdin

main_for_host! : List(Str) => {}
main_for_host! = main!
