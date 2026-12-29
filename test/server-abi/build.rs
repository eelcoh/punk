//! Link the fixture against the same compiler and host that build server apps.

use std::{env, path::PathBuf, process::Command};

fn main() {
    let manifest = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap());
    let repo = manifest.join("../..");
    let punk = repo.join("zig-out/bin/punk");
    let app = manifest.join("Roundtrip.punk");
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let archive = out.join("libapp.a");

    for path in [
        &app,
        &manifest.join("punk.toml"),
        &punk,
        &repo.join("zig-out/libexec/punk"),
    ] {
        println!("cargo:rerun-if-changed={}", path.display());
    }
    for entry in std::fs::read_dir(repo.join("platforms/server")).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().is_some_and(|ext| ext == "roc") {
            println!("cargo:rerun-if-changed={}", path.display());
        }
    }

    let target = match env::var("TARGET").unwrap().as_str() {
        "x86_64-unknown-linux-gnu" => "x64glibc",
        "aarch64-unknown-linux-gnu" => "arm64glibc",
        "x86_64-unknown-linux-musl" => "x64musl",
        "aarch64-unknown-linux-musl" => "arm64musl",
        "x86_64-apple-darwin" => "x64mac",
        "aarch64-apple-darwin" => "arm64mac",
        other => panic!("punk's server platform has no target for {other} yet"),
    };
    let status = Command::new(&punk)
        .arg("build")
        .arg(format!("--target={target}"))
        .arg(format!("--output={}", archive.display()))
        .arg(&app)
        .status()
        .unwrap_or_else(|err| {
            panic!(
                "could not run {}: {err}. Run zig build first",
                punk.display()
            )
        });
    assert!(status.success(), "punk build failed for {}", app.display());

    println!("cargo:rustc-env=PUNK_APP_ARCHIVE={}", archive.display());
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=app");
    if target.ends_with("glibc") || target.ends_with("musl") {
        // GNU ld scans archives once left-to-right. Rust links with it for musl
        // (#588), on Linux ARM64, and on x86-64 when it doesn't come from rustup (Fedora's own
        // Rust, #585).
        // `REQUIRED_HOST_SYMBOLS` and the test harness pull in `punk-server` after
        // `libapp.a`, and it references Roc entry points back in `libapp.a`.
        println!("cargo:rustc-link-arg={}", archive.display());
    }
    write_hosted_symbols(&repo.join("zig-out/libexec/punk-project"), &punk, &out);
}

fn write_hosted_symbols(
    project_cli: &std::path::Path,
    punk: &std::path::Path,
    out: &std::path::Path,
) {
    let output = Command::new(project_cli)
        .arg(punk)
        .arg("hosted-symbols")
        .arg("server")
        .output()
        .unwrap_or_else(|e| {
            panic!(
                "could not run {} hosted-symbols ({e})",
                project_cli.display()
            )
        });
    assert!(
        output.status.success(),
        "punk-project hosted-symbols server failed: {}",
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
        "punk-project hosted-symbols server returned no symbols"
    );
    for sym in &symbols {
        let mut bytes = sym.bytes();
        let valid = bytes
            .next()
            .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
            && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_');
        assert!(
            valid,
            "punk-project hosted-symbols server returned an invalid symbol name: {sym:?}"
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
