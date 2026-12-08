//! Compiles the punk app into `libapp.a` with `punk build`, and links it
//! into this crate. The compiler is `punk` on your PATH, or the one in the `PUNK` environment
//! variable.

use std::path::PathBuf;
use std::process::Command;

fn main() {
    let manifest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let app_dir = manifest.join("../..").canonicalize().unwrap();
    let app = std::env::var_os("PUNK_ENTRY")
        .map(PathBuf::from)
        .unwrap_or_else(|| app_dir.join("@project-entry@"));
    let out = PathBuf::from(std::env::var("OUT_DIR").unwrap());
    let punk = std::env::var_os("PUNK")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("punk"));

    println!("cargo:rerun-if-env-changed=PUNK");
    println!("cargo:rerun-if-env-changed=PUNK_ENTRY");
    if punk.is_absolute() {
        println!("cargo:rerun-if-changed={}", punk.display());
    }
    let platform = "@platform@";
    let source_dir = app.parent().unwrap();
    println!("cargo:rerun-if-changed={}", app.display());
    if source_dir != app_dir {
        println!("cargo:rerun-if-changed={}", source_dir.display());
    }
    // The project manifest, schema, and modules next to them.
    for entry in std::fs::read_dir(&app_dir).unwrap().flatten() {
        let path = entry.path();
        if matches!(
            path.extension().and_then(|e| e.to_str()),
            Some("punk" | "sql" | "toml")
        ) {
            println!("cargo:rerun-if-changed={}", path.display());
        }
    }

    let target = match std::env::var("TARGET").unwrap().as_str() {
        "x86_64-unknown-linux-gnu" => "x64glibc",
        "aarch64-unknown-linux-gnu" => "arm64glibc",
        "x86_64-unknown-linux-musl" => "x64musl",
        "aarch64-unknown-linux-musl" => "arm64musl",
        "x86_64-apple-darwin" => "x64mac",
        "aarch64-apple-darwin" => "arm64mac",
        // Freestanding ELF at the baseline CPU level: Hermit's QEMU CPU model has no AVX.
        "x86_64-unknown-hermit" => "x64v1elf",
        other => panic!("punk's {platform} platform has no target for {other} yet"),
    };
    let archive = out.join("libapp.a");
    let status = Command::new(&punk)
        .arg("build")
        .arg(format!("--target={target}"))
        .arg(format!("--output={}", archive.display()))
        .arg(&app)
        .status()
        .unwrap_or_else(|e| {
            panic!(
                "could not run {} ({e}); install punk-lang, or set PUNK to the compiler",
                punk.display()
            )
        });
    assert!(status.success(), "punk build failed for {}", app.display());

    // The app's capabilities.json (`punk check --schema`), for the limits the server applies;
    // without one, an empty object: no limits.
    if @postgres@ {
        let schema = source_dir.join("schema.sql");
        println!("cargo:rerun-if-changed={}", schema.display());
        std::fs::copy(&schema, out.join("schema.sql"))
            .unwrap_or_else(|e| panic!("could not copy {}: {e}", schema.display()));
    }
    if @mongo@ {
        let schema = source_dir.join("mongo.json");
        println!("cargo:rerun-if-changed={}", schema.display());
        let json = std::fs::read_to_string(&schema)
            .unwrap_or_else(|_| "{\"collections\":[]}".to_owned());
        std::fs::write(out.join("mongo.json"), json).unwrap();
    }
    let capabilities = source_dir.join("capabilities.json");
    println!("cargo:rerun-if-changed={}", capabilities.display());
    let json = std::fs::read_to_string(&capabilities).unwrap_or_else(|_| "{}".to_owned());
    std::fs::write(out.join("capabilities.json"), json).unwrap();

    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=app");
}
