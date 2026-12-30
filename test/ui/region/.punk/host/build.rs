//! Compiles the punk app (`../../src/Main.punk`) with punk's compiler into `libapp.a`, and
//! links it into this crate. The compiler is `zig-out/bin/punk` of this repository (run
//! `zig build` first), or the one in the `PUNK` environment variable.

use std::path::PathBuf;
use std::process::Command;

fn main() {
    let manifest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let project = manifest.join("../..");
    let repo = project.join("../../..");
    let app = std::env::var_os("PUNK_ENTRY")
        .map(PathBuf::from)
        .unwrap_or_else(|| project.join("src/Main.punk"));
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
    println!("cargo:rerun-if-env-changed=PUNK_ENTRY");
    let source_dir = app.parent().unwrap();
    println!("cargo:rerun-if-changed={}", source_dir.display());
    println!(
        "cargo:rerun-if-changed={}",
        project.join("punk.toml").display()
    );
    println!("cargo:rerun-if-changed={}", punk.display());
    for dir in ["platforms/tui", "packages/json"] {
        for entry in std::fs::read_dir(repo.join(dir)).unwrap().flatten() {
            let path = entry.path();
            if matches!(
                path.extension().and_then(|e| e.to_str()),
                Some("roc" | "punk")
            ) {
                println!("cargo:rerun-if-changed={}", path.display());
            }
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
    println!("cargo:rustc-link-lib=static=app");
    if target.ends_with("glibc") || target.ends_with("musl") {
        // GNU ld scans archives once left-to-right. Rust links with it for musl
        // (#588), on Linux ARM64, and on x86-64 when it doesn't come from rustup (Fedora's own
        // Rust, #585).
        // `REQUIRED_HOST_SYMBOLS` (and the test harnesses) pull in `punk-server` /
        // `punk-tui` after `libapp.a`, and those crates reference Roc entry points
        // back in `libapp.a`. Pass the archive again at the end of every link.
        println!("cargo:rustc-link-arg={}", archive.display());
    }
    write_hosted_symbols(&punk, "tui", &out);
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

/// Generates `$OUT_DIR/hosted_symbols.rs` with a `#[used]` table of strong
/// references to every runtime and hosted symbol declared in the platform's
/// `main.roc` (#504).
fn write_hosted_symbols(punk: &std::path::Path, platform: &str, out: &std::path::Path) {
    let output = Command::new(punk_project(punk))
        .arg(punk)
        .arg("hosted-symbols")
        .arg(platform)
        .output()
        .unwrap_or_else(|e| {
            panic!(
                "could not run punk-project hosted-symbols next to {} ({e})",
                punk.display()
            )
        });
    assert!(
        output.status.success(),
        "punk-project hosted-symbols {platform} failed: {}",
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
        "punk-project hosted-symbols {platform} returned no symbols"
    );
    for sym in &symbols {
        let mut bytes = sym.bytes();
        let valid = bytes
            .next()
            .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
            && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_');
        assert!(
            valid,
            "punk-project hosted-symbols {platform} returned an invalid symbol name: {sym:?}"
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
