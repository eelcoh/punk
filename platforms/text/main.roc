platform ""
    requires {
        run : Str -> Str
    }
    exposes []
    packages {}
    provides { "roc_run": run_for_host }
    targets: {
        inputs_dir: "targets/",
        wasm32: {
            inputs: ["host.wasm", app],
            exports: ["punk_abi", "punk_input", "punk_run", "punk_output_len", "punk_release", "punk_live"],
        },
    }

run_for_host : Str -> Str
run_for_host = run
