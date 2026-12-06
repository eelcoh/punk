platform "browser-counter"
    requires { update : U64 -> U64 }
    exposes []
    packages {}
    provides { "roc_update": update_for_host }
    targets: {
        inputs_dir: "targets/",
        wasm32: { inputs: ["host.wasm", app], exports: ["update"] },
    }

update_for_host : U64 -> U64
update_for_host = update
