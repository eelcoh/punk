//! Compiles the punk app into `libapp.a` with `punk build`, and links it
//! into this crate. The compiler is `punk` on your PATH, or the one in the `PUNK` environment
//! variable.

use std::path::PathBuf;
use std::process::Command;

fn main() {
    let manifest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    // Explicit hosts can live under rust/ rather than the member's .punk/host.
    // punk build passes this root; direct Cargo builds configure the same member.
    let app_dir = std::env::var_os("PUNK_APP_DIR")
        .map(|path| manifest.join(path))
        .unwrap_or_else(|| manifest.join("../.."))
        .canonicalize()
        .expect("PUNK_APP_DIR must name the punk member directory");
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
    println!("cargo:rerun-if-env-changed=PUNK_ENTRY");
    println!("cargo:rerun-if-env-changed=PUNK_APP_DIR");
    println!("cargo:rerun-if-env-changed=PUNK_CAPABILITIES");
    if punk.is_absolute() {
        println!("cargo:rerun-if-changed={}", punk.display());
    }
    // punk build already selected and checked its entry. Direct Cargo builds
    // resolve it here, through the same project model and workspace pin.
    let app = std::env::var_os("PUNK_ENTRY")
        .map(|path| app_dir.join(path))
        .unwrap_or_else(|| {
            let selected = Command::new(punk_project(&punk))
                .arg(&punk)
                .arg("host-entry")
                .current_dir(&app_dir)
                .output()
                .expect("could not resolve the punk member for this host");
            assert!(
                selected.status.success(),
                "could not resolve punk host member: {}",
                String::from_utf8_lossy(&selected.stderr)
            );
            let selected = String::from_utf8(selected.stdout).expect("member entry is not UTF-8");
            PathBuf::from(selected.trim_end())
        });
    let platform = "server";
    if platform == "server" {
        let configured = Command::new(&punk)
            .arg("host-features")
            .current_dir(&app_dir)
            .output()
            .expect("could not read server host feature selection");
        assert!(
            configured.status.success(),
            "could not read server host feature selection"
        );
        let telemetry = match configured.stdout.as_slice() {
            b"otel\n" => true,
            b"" => false,
            _ => panic!("invalid server host feature selection"),
        };
        assert!(
            !telemetry || std::env::var_os("CARGO_FEATURE_OTEL").is_some(),
            "telemetry requires the generated host's otel feature: use punk build or --features otel"
        );
        println!("cargo:rustc-env=PUNK_TELEMETRY_OTLP={telemetry}");
    }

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

    // In a workspace (ADR 0032) the app also has the libraries in `libs/` of the root.
    for root in app_dir.ancestors().skip(1) {
        let path = root.join("punk.toml");
        let is_root = std::fs::read_to_string(&path).is_ok_and(|text| {
            text.lines()
                .any(|line| line.trim().starts_with("[workspace]"))
        });
        if is_root {
            println!("cargo:rerun-if-changed={}", path.display());
            let libs = root.join("libs");
            if libs.is_dir() {
                println!("cargo:rerun-if-changed={}", libs.display());
            }
            break;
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
        .current_dir(&app_dir)
        .status()
        .unwrap_or_else(|e| {
            panic!(
                "could not run {} ({e}); install punk-lang, or set PUNK to the compiler",
                punk.display()
            )
        });
    assert!(status.success(), "punk build failed for {}", app.display());

    if true {
        let schema = source_dir.join("schema.sql");
        println!("cargo:rerun-if-changed={}", schema.display());
        std::fs::copy(&schema, out.join("schema.sql"))
            .unwrap_or_else(|e| panic!("could not copy {}: {e}", schema.display()));
        if target == "x64v1elf" {
            write_hermit_ca(&app_dir, &out);
        }
    }
    if false {
        let schema = source_dir.join("mongo.json");
        println!("cargo:rerun-if-changed={}", schema.display());
        let json =
            std::fs::read_to_string(&schema).unwrap_or_else(|_| "{\"collections\":[]}".to_owned());
        std::fs::write(out.join("mongo.json"), json).unwrap();
    }
    // The app's .punk/capabilities.json (`punk check --schema`), for the limits the server
    // applies; without one, an empty object: no limits. For one release the old place next to
    // the app still works, with a warning; both at once is an error (ADR 0029).
    let capabilities = std::env::var_os("PUNK_CAPABILITIES")
        .map(|path| app_dir.join(path))
        .unwrap_or_else(|| app_dir.join(".punk/capabilities.json"));
    let old = source_dir.join("capabilities.json");
    // Only a file that is there: cargo reruns a build script on every build for a missing one.
    for path in [&capabilities, &old] {
        if path.exists() {
            println!("cargo:rerun-if-changed={}", path.display());
        }
    }
    let json = match (
        std::fs::read_to_string(&capabilities),
        std::fs::read_to_string(&old),
    ) {
        (Ok(_), Ok(_)) => panic!(
            "{} and {} are both there: delete the old {}, and run `punk check --schema` on the app",
            capabilities.display(),
            old.display(),
            old.display()
        ),
        (Ok(json), Err(_)) => json,
        (Err(_), Ok(json)) => {
            println!(
                "cargo:warning={} is the old place of capabilities.json: run `punk check --schema` on the app, which moves it to {}",
                old.display(),
                capabilities.display()
            );
            json
        }
        (Err(_), Err(_)) => "{}".to_owned(),
    };
    std::fs::write(out.join("capabilities.json"), json).unwrap();

    if platform == "tui" {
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
    }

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
    write_hosted_symbols(&punk, platform, &out);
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

/// Writes optional custom CA PEM bytes to `$OUT_DIR/database-ca.pem` for Hermit builds.
/// Hermit's Multiboot loader (`hermit-loader`) caps `-append` below typical CA sizes, so
/// custom CAs for QEMU/Firecracker unikernel images are embedded at build time from either
/// `DATABASE_CA` (base64-encoded PEM) or `ca.pem` next to `punk.toml` (plain PEM).
#[allow(dead_code)]
fn write_hermit_ca(app_dir: &std::path::Path, out: &std::path::Path) {
    let ca_file = app_dir.join("ca.pem");
    println!("cargo:rerun-if-changed={}", ca_file.display());
    println!("cargo:rerun-if-env-changed=DATABASE_CA");

    let env_ca = match std::env::var("DATABASE_CA") {
        Ok(value) => Some(value),
        Err(std::env::VarError::NotPresent) => None,
        Err(std::env::VarError::NotUnicode(_)) => panic!("DATABASE_CA: not valid UTF-8"),
    };
    let has_file = ca_file.exists();
    if env_ca.is_some() && has_file {
        panic!("both DATABASE_CA and ca.pem are set: use one or the other");
    }

    let pem = if let Some(b64) = env_ca {
        decode_base64_ca(&b64)
    } else if has_file {
        let bytes = std::fs::read(&ca_file)
            .unwrap_or_else(|e| panic!("could not read {}: {e}", ca_file.display()));
        assert!(
            !bytes.iter().all(u8::is_ascii_whitespace),
            "ca.pem is empty"
        );
        bytes
    } else {
        Vec::new()
    };
    std::fs::write(out.join("database-ca.pem"), pem).unwrap();
}

#[allow(dead_code)]
fn decode_base64_ca(input: &str) -> Vec<u8> {
    let clean: Vec<u8> = input.bytes().filter(|b| !b.is_ascii_whitespace()).collect();
    assert!(!clean.is_empty(), "DATABASE_CA is empty");
    assert!(clean.len().is_multiple_of(4), "DATABASE_CA: invalid base64");
    let val = |b: u8| -> u8 {
        match b {
            b'A'..=b'Z' => b - b'A',
            b'a'..=b'z' => b - b'a' + 26,
            b'0'..=b'9' => b - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => panic!("DATABASE_CA: invalid base64"),
        }
    };
    let mut out = Vec::with_capacity(clean.len() / 4 * 3);
    for (idx, chunk) in clean.chunks_exact(4).enumerate() {
        let is_last = idx + 1 == clean.len() / 4;
        let a = val(chunk[0]);
        let b = val(chunk[1]);
        match (chunk[2], chunk[3]) {
            (b'=', b'=') if is_last => {
                assert!((b & 0x0f) == 0, "DATABASE_CA: invalid base64");
                out.push((a << 2) | (b >> 4));
            }
            (c_byte, b'=') if is_last => {
                let c = val(c_byte);
                assert!((c & 0x03) == 0, "DATABASE_CA: invalid base64");
                out.push((a << 2) | (b >> 4));
                out.push((b << 4) | (c >> 2));
            }
            (c_byte, d_byte) => {
                let c = val(c_byte);
                let d = val(d_byte);
                out.push((a << 2) | (b >> 4));
                out.push((b << 4) | (c >> 2));
                out.push((c << 6) | d);
            }
        }
    }
    out
}

/// Generates `$OUT_DIR/hosted_symbols.rs` with a `#[used]` table of strong
/// references to every runtime and hosted symbol declared in the platform's
/// `main.roc` (#504). Roc emits hosted calls as weak references, and `rust-lld`
/// silently ignores `-Wl,-u,<sym>` when the app never calls the symbol, so a
/// real reference table is needed to fail at link time on every linker and for
/// downstream `rlib` embedders.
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
