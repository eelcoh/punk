//! Compiles the punk app (`../../src/Main.punk`) into `libapp.a` with `punk build`, and links it
//! into this crate. The compiler is `punk` on your PATH, or the one in the `PUNK` environment
//! variable.

use std::path::PathBuf;
use std::process::Command;

fn main() {
    let manifest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let app_dir = manifest.join("../..");
    let source_dir = app_dir.join("src");
    let app = source_dir.join("Main.punk");
    let out = PathBuf::from(std::env::var("OUT_DIR").unwrap());
    let punk = std::env::var_os("PUNK")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("punk"));

    println!("cargo:rerun-if-env-changed=PUNK");
    // PUNK is the public bin/punk command. A rebuild can replace the
    // compiler or change the release without changing the launcher.
    if punk.ends_with("bin/punk") {
        let prefix = punk.parent().unwrap().parent().unwrap();
        for file in ["libexec/punk", "VERSION"] {
            let path = prefix.join(file);
            if path.is_file() {
                println!("cargo:rerun-if-changed={}", path.display());
            }
        }
    }
    // The app and its own modules.
    println!(
        "cargo:rerun-if-changed={}",
        app_dir.join("punk.toml").display()
    );
    for entry in std::fs::read_dir(&source_dir).unwrap().flatten() {
        let path = entry.path();
        if matches!(
            path.extension().and_then(|e| e.to_str()),
            Some("punk" | "sql")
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
        other => panic!("punk's tui platform has no target for {other} yet"),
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

    // The app's host commands ([tui.commands] in punk.toml, ADR 0028): the `Commands` trait
    // that src/lib.rs includes.
    let commands = out.join("commands.rs");
    let status = Command::new(punk_project(&punk))
        .current_dir(&app_dir)
        .arg(&punk)
        .arg("tui-commands")
        .arg(&commands)
        .status()
        .unwrap_or_else(|e| {
            panic!(
                "could not run punk-project next to {} ({e})",
                punk.display()
            )
        });
    assert!(
        status.success(),
        "punk could not write {}",
        commands.display()
    );

    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=app");
}

/// `punk-project`, which writes the host commands: next to the compiler (`libexec/punk`), or in
/// `../libexec` of the `punk` command (`bin/punk`, also when it is found on the PATH).
fn punk_project(punk: &std::path::Path) -> PathBuf {
    let found = if punk.components().count() > 1 {
        punk.to_path_buf()
    } else {
        std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default())
            .map(|dir| dir.join(punk))
            .find(|path| path.is_file())
            .unwrap_or_else(|| punk.to_path_buf())
    };
    let real = found.canonicalize().unwrap_or(found);
    let dir = real
        .parent()
        .unwrap_or(std::path::Path::new("."))
        .to_path_buf();
    let sibling = dir.join("punk-project");
    if sibling.is_file() {
        sibling
    } else {
        dir.join("../libexec/punk-project")
    }
}
