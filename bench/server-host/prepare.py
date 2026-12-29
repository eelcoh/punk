"""Turn a generated checkout scaffold into a native static host for the #211 probe."""

import argparse
import re
import shutil
from pathlib import Path


def replace_once(text: str, old: str, new: str) -> str:
    if text.count(old) != 1:
        raise ValueError(f"expected one scaffold occurrence of {old!r}")
    return text.replace(old, new)


def write_app_data(app: Path, output: Path, data: dict[str, str]) -> None:
    with (output / "app-data.c").open("w") as obj:
        for symbol, filename in data.items():
            raw = (app / filename).read_bytes()
            if not raw.strip() or b"\0" in raw:
                raise ValueError(f"{filename} must contain nonempty NUL-free app data")
            obj.write(f"const char punk_app_{symbol}[] = {{")
            obj.write(",".join(str(byte) for byte in raw + b"\0"))
            obj.write("};\n")


def prepare(app: Path, output: Path, variant: str, app_data_only: bool, test_host: bool) -> None:
    # Paths in the app's project (ADR 0029: capabilities.json is in .punk/).
    data = {"capabilities": ".punk/capabilities.json"}
    if variant == "postgres":
        data["schema"] = "src/schema.sql"
    if app_data_only:
        write_app_data(app, output, data)
        return

    host = app / ".punk" / "host"
    shutil.copytree(host, output, ignore=shutil.ignore_patterns("target", "vendor"))
    (output / "build.rs").unlink()

    manifest = output / "Cargo.toml"
    source = replace_once(manifest.read_text(), "[lib]\n", '[lib]\ncrate-type = ["staticlib"]\n')
    package = re.search(r'^name = "([a-zA-Z0-9_-]+)"$', source, re.MULTILINE)
    if package is None:
        raise ValueError("could not find the scaffold's crate name")
    crate = package[1].replace("-", "_")
    manifest.write_text(re.sub(r"(?m)^\[\[bin\]\]\n(?:(?!\[).*\n)*", "", source))

    library = output / "src" / "lib.rs"
    source = library.read_text()
    declarations = []
    checks = []
    for symbol, path in data.items():
        filename = Path(path).name
        name = f"punk_app_{symbol}"
        const = symbol.upper()
        source = replace_once(
            source,
            f'pub const {const}: &str = include_str!(concat!(env!("OUT_DIR"), "/{filename}"));',
            f"pub fn {symbol}() -> &'static str {{ app_text(core::ptr::addr_of!({name})) }}",
        )
        source = re.sub(rf"\b{const}\b", f"{symbol}()", source)
        declarations.append(f"    static {name}: core::ffi::c_char;")
        checks.append(
            f'    if {symbol}().trim().is_empty() {{\n'
            f'        eprintln!("missing linked app data: {filename}");\n'
            '        return 1;\n'
            '    }\n'
        )
    # The prebuilt static host drops build.rs and links against the matching release's app archive,
    # so OUT_DIR/hosted_symbols.rs is not generated here (#504).
    source = replace_once(
        source,
        "    let _ = core::hint::black_box(&REQUIRED_HOST_SYMBOLS);\n",
        "",
    )
    source = replace_once(
        source,
        '\n// Strong references to every runtime and hosted symbol declared by `platforms/server/main.roc` (#504).\n'
        'include!(concat!(env!("OUT_DIR"), "/hosted_symbols.rs"));\n',
        "",
    )

    if test_host:
        tests = (output / "tests" / "punk.rs").read_text()
        tests = tests.replace(f"use {crate} as _;\n", "")
        tests = replace_once(tests, "#[test]\nfn punk() {", "pub fn main() {")
        for symbol in data:
            tests = tests.replace(f"{crate}::{symbol.upper()}", f"crate::{symbol}()")
        (output / "src" / "test_runner.rs").write_text(tests)
        entry_module = "test_runner"
        entry_body = "    test_runner::main();\n    0\n"
    else:
        main = output / "src" / "main.rs"
        native = output / "src" / "native.rs"
        if variant == "postgres":
            main.replace(native)
        else:
            main.unlink()
        wiring = native.read_text()
        # The static probe uses lib.rs as its crate root. Both scaffold shapes
        # need the shared helper there, including Postgres' transplanted main.
        wiring = wiring.replace("mod telemetry;\n", "")
        telemetry = output / "src" / "telemetry.rs"
        helper = telemetry.read_text().replace(f"{crate}::CAPABILITIES", "crate::capabilities()")
        telemetry.write_text(helper.replace(f"{crate}::", "crate::"))
        source += "\nmod telemetry;\n"

        wiring = wiring.replace("use std::process::ExitCode;\n", "")
        wiring = re.sub(r"(?m)^(pub )?fn main\(\) -> (std::process::)?ExitCode", "pub fn main() -> i32", wiring)
        wiring = re.sub(r"(std::process::)?ExitCode::SUCCESS", "0", wiring)
        wiring = re.sub(r"(std::process::)?ExitCode::FAILURE", "1", wiring)
        for symbol in data:
            wiring = wiring.replace(f"{crate}::{symbol.upper()}", f"crate::{symbol}()")
        native.write_text(wiring.replace(f"{crate}::", "crate::"))

        entry_module = "native"
        entry_body = "    native::main()\n"

    library.write_text(
        source
        + '\nunsafe extern "C" {\n' + "\n".join(declarations) + "\n}\n"
        + """

fn app_text(ptr: *const core::ffi::c_char) -> &'static str {
    // The probe's generated C object supplies immutable, NUL-terminated UTF-8.
    unsafe { std::ffi::CStr::from_ptr(ptr) }.to_str().expect("invalid app data")
}

"""
        + f"mod {entry_module};\n\n"
        + """#[unsafe(no_mangle)]
pub extern "C" fn main() -> i32 {
"""
        + "".join(checks)
        + entry_body
        + """}
"""
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("variant", choices=("http", "postgres"))
    parser.add_argument("app", type=Path, help="fresh project generated from the checkout")
    parser.add_argument("output", type=Path, help="new directory for the probe crate")
    parser.add_argument("--app-data-only", action="store_true")
    parser.add_argument("--test-host", action="store_true")
    args = parser.parse_args()
    prepare(args.app, args.output, args.variant, args.app_data_only, args.test_host)
