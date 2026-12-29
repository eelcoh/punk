//! Compiles `../../src/Main.punk` with `punk build` into `libapp.a`, generates the typed
//! `Commands` trait with `punk-project tui-commands`, and verifies the pinned punk compiler
//! version before compiling.

use std::path::{Path, PathBuf};
use std::process::Command;

/// The punk-lang release this crate targets. Override with `PUNK_VERSION_PIN` when testing a
/// different release.
const PINNED_PUNK_VERSION: &str = "v0.1.12";

fn main() {
    let manifest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let repo = manifest.join("../../../../..");
    let project = manifest.join("../..");
    let app = project.join("src/Main.punk");
    let out = PathBuf::from(std::env::var("OUT_DIR").unwrap());
    let punk = std::env::var_os("PUNK")
        .map(PathBuf::from)
        .unwrap_or_else(|| repo.join("zig-out/bin/punk"));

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
    println!("cargo:rerun-if-env-changed=PUNK_VERSION_PIN");
    println!("cargo:rerun-if-changed={}", app.display());
    println!(
        "cargo:rerun-if-changed={}",
        project.join("punk.toml").display()
    );
    println!("cargo:rerun-if-changed={}", punk.display());
    for dir in ["platforms/tui", "packages/json"] {
        if let Ok(entries) = std::fs::read_dir(repo.join(dir)) {
            for entry in entries.flatten() {
                let path = entry.path();
                if matches!(
                    path.extension().and_then(|e| e.to_str()),
                    Some("roc" | "punk")
                ) {
                    println!("cargo:rerun-if-changed={}", path.display());
                }
            }
        }
    }

    check_punk_version(&punk);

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
                "could not run {} ({e}); build the compiler with `zig build`, or set PUNK",
                punk.display()
            )
        });
    assert!(status.success(), "punk build failed for {}", app.display());

    // The app's host commands ([tui.commands] in punk.toml, ADR 0028): the `Commands` trait
    // that src/lib.rs includes.
    let commands = out.join("commands.rs");
    let status = Command::new(punk_project(&punk))
        .current_dir(&project)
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
    if target.ends_with("glibc") || target.ends_with("musl") {
        // GNU ld (musl, Linux ARM64, and x86-64 with a distribution's own Rust, #585, #588)
        // scans archives once left-to-right, and cargo:rustc-link-arg does not propagate through
        // an rlib to downstream binaries (`examples/embed`).
        println!("cargo:rustc-link-lib=static:+whole-archive,-bundle=app");
    } else {
        println!("cargo:rustc-link-lib=static=app");
    }
    write_hosted_symbols(&punk, &out);
}

/// Checks `punk --version` against the pinned release version so a mismatched compiler fails
/// loudly with an actionable message instead of an obscure link or ABI error.
fn check_punk_version(punk: &Path) {
    let explicit_pin = std::env::var("PUNK_VERSION_PIN").ok();
    let expected = explicit_pin.as_deref().unwrap_or(PINNED_PUNK_VERSION);
    let output = Command::new(punk)
        .arg("--version")
        .output()
        .unwrap_or_else(|e| {
            panic!(
                "could not run {} --version ({e}); install punk-lang {expected} or set PUNK",
                punk.display()
            )
        });
    assert!(
        output.status.success(),
        "{} --version failed with {}",
        punk.display(),
        output.status
    );
    let stdout = String::from_utf8_lossy(&output.stdout);
    let line = stdout.lines().next().unwrap_or("").trim();
    if let Some(actual) = line.strip_prefix("punk-lang ").map(str::trim) {
        if actual != expected {
            panic!(
                "punk compiler version mismatch: expected {expected}, found {actual} ({}). \
                 Install punk-lang {expected} or set PUNK to that release.",
                punk.display()
            );
        }
    } else if !(explicit_pin.is_some() && !line.is_empty() && line == expected) {
        panic!(
            "unexpected output from {} --version: {line:?} (expected \"punk-lang {expected}\"). \
             Install punk-lang {expected}, or set PUNK_VERSION_PIN to override for an in-tree build.",
            punk.display()
        );
    }
}

/// `punk-project`, which writes the host commands: next to the compiler (`libexec/punk`), or in
/// `../libexec` of the `punk` command (`bin/punk`, also when it is found on the PATH).
fn punk_project(punk: &Path) -> PathBuf {
    let found = if punk.components().count() > 1 {
        punk.to_path_buf()
    } else {
        std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default())
            .map(|dir| dir.join(punk))
            .find(|path| path.is_file())
            .unwrap_or_else(|| punk.to_path_buf())
    };
    let real = found.canonicalize().unwrap_or(found);
    let dir = real.parent().unwrap_or(Path::new(".")).to_path_buf();
    let sibling = dir.join("punk-project");
    if sibling.is_file() {
        sibling
    } else {
        dir.join("../libexec/punk-project")
    }
}

/// Generates `$OUT_DIR/hosted_symbols.rs` with strong references to every runtime
/// and hosted symbol declared by `platforms/tui/main.roc` (#504). Because this
/// crate is a library (`rlib`), a `#[used]` table propagates to downstream
/// binaries (`examples/embed`), unlike `cargo:rustc-link-arg`.
fn write_hosted_symbols(punk: &Path, out: &Path) {
    let output = Command::new(punk_project(punk))
        .arg(punk)
        .arg("hosted-symbols")
        .arg("tui")
        .output()
        .unwrap_or_else(|e| {
            panic!(
                "could not run punk-project hosted-symbols next to {} ({e})",
                punk.display()
            )
        });
    assert!(
        output.status.success(),
        "punk-project hosted-symbols tui failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let list = String::from_utf8(output.stdout).expect("hosted-symbols output is not UTF-8");
    let symbols: Vec<&str> = list
        .lines()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect();
    assert!(
        !symbols.is_empty(),
        "punk-project hosted-symbols tui returned no symbols"
    );
    for sym in &symbols {
        let mut bytes = sym.bytes();
        let valid = bytes
            .next()
            .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
            && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_');
        assert!(
            valid,
            "punk-project hosted-symbols tui returned an invalid symbol name: {sym:?}"
        );
    }
    let mut rust = String::from("unsafe extern \"C\" {\n");
    for sym in &symbols {
        rust.push_str(&format!("    fn {sym}();\n"));
    }
    rust.push_str("}\n\n#[used]\nstatic REQUIRED_HOST_SYMBOLS: [unsafe extern \"C\" fn(); ");
    rust.push_str(&symbols.len().to_string());
    rust.push_str("] = [\n");
    for sym in &symbols {
        rust.push_str(&format!("    {sym},\n"));
    }
    rust.push_str("];\n");
    std::fs::write(out.join("hosted_symbols.rs"), rust).unwrap();
}
