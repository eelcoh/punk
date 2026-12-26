//! punk's build. The compiler is Roc's (the `roc` dependency, a pinned commit
//! of eelcoh/roc), built with punk's seam in it (`-Dpunk=src/`), and
//! installed as `zig-out/bin/punk`.
//!
//!     zig build          the compiler, as zig-out/bin/punk
//!     zig build test     the translator's unit tests

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const roc = b.dependency("roc", .{
        .target = target,
        .optimize = optimize,
        .punk = b.path("src"),
        // Roc's coverage steps pull in kcov on linux-aarch64; punk needs none.
        .coverage = false,
    });
    const libexec: std.Build.InstallDir = .{ .custom = "libexec" };
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(rocBinary(roc), libexec, "punk").step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(b.path("tools/release/punk.sh"), "punk").step);

    // Compile the Postgres renderer for this computer. The same Rust sources
    // are used by the host; the helper needs only Rust's standard library.
    if (target.result.cpu.arch == b.graph.host.result.cpu.arch and
        target.result.os.tag == b.graph.host.result.os.tag)
    renderer_step: {
        if (b.findProgram(.{ .names = &.{"rustc"} }) == null) {
            b.getInstallStep().dependOn(&b.addFail("Building punk-render-query requires rustc on PATH. Install Rust with rustup (see platforms/cli/host/rust-toolchain.toml).").step);
            break :renderer_step;
        }
        const renderer = b.addSystemCommand(&.{ "rustc", "--edition=2024", "-O", "--crate-name", "punk_render_query" });
        renderer.addFileArg(b.path("platforms/server/postgres/src/standalone_render.rs"));
        renderer.addFileInput(b.path("platforms/server/postgres/src/query_ir.rs"));
        renderer.addFileInput(b.path("platforms/server/postgres/src/render_query_cli.rs"));
        renderer.addFileInput(b.path("platforms/server/host/src/capabilities.rs"));
        renderer.addArg("-o");
        const binary = renderer.addOutputFileArg("punk-render-query");
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(binary, libexec, "punk-render-query").step);
    }

    // Buffer formatting uses punk's formatter directly, with the file's import context.
    const fmt_stdin = b.addExecutable(.{ .name = "punk-fmt", .root_module = b.createModule(.{
        .root_source_file = b.path("src/punk/fmt_stdin.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.getInstallStep().dependOn(&b.addInstallArtifact(fmt_stdin, .{ .dest_dir = .{ .override = libexec } }).step);

    // Compiler-generated review briefs (`punk review`) run purely on the translator.
    const review_cli = b.addExecutable(.{ .name = "punk-review", .root_module = b.createModule(.{
        .root_source_file = b.path("src/punk/review_cli.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.getInstallStep().dependOn(&b.addInstallArtifact(review_cli, .{ .dest_dir = .{ .override = libexec } }).step);

    // Enforced semantic versioning (`punk diff` and `punk bump`, ADR 0003).
    const pkg_cli = b.addExecutable(.{ .name = "punk-pkg", .root_module = b.createModule(.{
        .root_source_file = b.path("src/punk/pkg_cli.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.getInstallStep().dependOn(&b.addInstallArtifact(pkg_cli, .{ .dest_dir = .{ .override = libexec } }).step);

    const docs_cli = b.addExecutable(.{ .name = "punk-docs", .root_module = b.createModule(.{
        .root_source_file = b.path("src/punk/docs_cli.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.getInstallStep().dependOn(&b.addInstallArtifact(docs_cli, .{ .dest_dir = .{ .override = libexec } }).step);

    const project_cli = b.addExecutable(.{ .name = "punk-project", .root_module = b.createModule(.{
        .root_source_file = b.path("src/punk/project_cli.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.getInstallStep().dependOn(&b.addInstallArtifact(project_cli, .{ .dest_dir = .{ .override = libexec } }).step);

    const secrets_cli = b.addExecutable(.{ .name = "punk-secrets", .root_module = b.createModule(.{
        .root_source_file = b.path("src/punk/secrets_cli.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    b.getInstallStep().dependOn(&b.addInstallArtifact(secrets_cli, .{ .dest_dir = .{ .override = libexec } }).step);

    // Roc's builtins, which src/punk/gen_llms.py and gen_stdlib.py read.
    const builtins = b.addInstallFile(roc.path("src/build/roc/Builtin.roc"), "share/roc/Builtin.roc");
    b.getInstallStep().dependOn(&builtins.step);

    addBrowserRunner(b, roc);

    const counter_host = b.addObject(.{
        .name = "browser-counter-host",
        .root_module = b.createModule(.{
            .root_source_file = b.path("platforms/browser/example/platform/host.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .ReleaseSmall,
            .pic = true,
        }),
    });
    counter_host.root_module.addAnonymousImport("roc_host_tracking", .{ .root_source_file = roc.path("src/host_alloc/tracking.zig") });
    const counter_source = b.addWriteFiles();
    const counter_entry = counter_source.addCopyFile(b.path("platforms/browser/example/Counter.punk"), "Counter.punk");
    _ = counter_source.addCopyFile(b.path("platforms/browser/example/platform/main.roc"), "platform/main.roc");
    _ = counter_source.addCopyFile(counter_host.getEmittedBin(), "platform/targets/wasm32/host.wasm");
    const link_counter = std.Build.Step.Run.create(b, "link browser counter");
    if (b.graph.environ_map.get("PUNK")) |path| {
        // An installed launcher can select a new compiler without changing itself.
        link_counter.has_side_effects = true;
        link_counter.addFileArg(.{ .cwd_relative = path });
    } else {
        link_counter.addFileArg(rocBinary(roc));
    }
    link_counter.addArgs(&.{ "build", "--target=wasm32" });
    const counter_wasm = link_counter.addPrefixedOutputFileArg("--output=", "counter.wasm");
    link_counter.addFileArg(counter_entry);
    const counter = b.step("browser-counter", "Build the Punk WebAssembly counter and its browser host");
    counter.dependOn(&b.addInstallFileWithDir(counter_wasm, .{ .custom = "browser-counter" }, "counter.wasm").step);
    counter.dependOn(&b.addInstallFileWithDir(b.path("platforms/browser/example/index.html"), .{ .custom = "browser-counter" }, "index.html").step);
    counter.dependOn(&b.addInstallFileWithDir(b.path("platforms/browser/example/counter.mjs"), .{ .custom = "browser-counter" }, "counter.mjs").step);
    counter.dependOn(&b.addInstallFileWithDir(b.path("platforms/browser/example/host.mjs"), .{ .custom = "browser-counter" }, "host.mjs").step);
    // The site check links a crashing fixture with the same host as the counter.
    counter.dependOn(&b.addInstallFileWithDir(b.path("platforms/browser/example/platform/main.roc"), .{ .custom = "browser-counter" }, "platform/main.roc").step);
    counter.dependOn(&b.addInstallFileWithDir(counter_host.getEmittedBin(), .{ .custom = "browser-counter" }, "platform/targets/wasm32/host.wasm").step);

    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/punk/test.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const secrets_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/punk/secrets_cli.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const test_step = b.step("test", "Run the translator's unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(secrets_tests).step);
}

fn addBrowserRunner(b: *std.Build, roc: *std.Build.Dependency) void {
    const browser = b.step("browser-runner", "Build the WebAssembly translator and evaluator for editable examples");
    const json_dir = b.option([]const u8, "browser-json-source", "Path to packages/json from punk-lang v0.1.8") orelse {
        browser.dependOn(&b.addFail("Set -Dbrowser-json-source to packages/json from punk-lang v0.1.8").step);
        return;
    };
    const snapshot = b.addWriteFiles();
    for ([_][]const u8{ "Value.punk", "Encode.punk" }) |file| {
        const source: std.Build.LazyPath = .{ .cwd_relative = b.pathJoin(&.{ json_dir, file }) };
        _ = snapshot.addCopyFile(source, file);
        browser.dependOn(&b.addInstallFileWithDir(source, .{ .custom = "browser" }, file).step);
    }
    const snapshot_module = snapshot.add("snapshot.zig",
        \\pub const value = @embedFile("Value.punk");
        \\pub const encode = @embedFile("Encode.punk");
    );
    const browser_translator = b.addExecutable(.{
        .name = "punk-translate",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/punk/browser_translate.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .ReleaseSmall,
        }),
    });
    browser_translator.entry = .disabled;
    browser_translator.rdynamic = true;
    browser_translator.root_module.addAnonymousImport("json_snapshot", .{ .root_source_file = snapshot_module });
    browser.dependOn(&b.addInstallFileWithDir(browser_translator.getEmittedBin(), .{ .custom = "browser" }, "punk-translate.wasm").step);

    installRocEvaluator(b, roc, browser);
}

// The runner protocol lives in docs/tutorial/browser. This adapter uses a
// private build step of the pinned Roc evaluator (ADR 0008).
fn installRocEvaluator(b: *std.Build, roc: *std.Build.Dependency, browser: *std.Build.Step) void {
    const repl_steps = if (roc.builder.top_level_steps.get("build-repl-wasm")) |repl_step|
        repl_step.step.dependencies.items
    else
        &.{};
    for (repl_steps) |step| {
        if (step.cast(std.Build.Step.InstallFile)) |file| {
            if (std.mem.eql(u8, std.fs.path.basename(file.dest_rel_path), "repl.wasm")) {
                browser.dependOn(&b.addInstallFileWithDir(file.source, .{ .custom = "browser" }, "repl.wasm").step);
                break;
            }
        }
    } else browser.dependOn(&b.addFail("Roc's build-repl-wasm step must provide repl.wasm").step);
}

/// The `roc` binary that Roc's build installs. On macOS Roc installs a copy
/// with its exports stripped (an install of a file, not of the artifact), so
/// `roc.artifact("roc")` would not find it there.
fn rocBinary(roc: *std.Build.Dependency) std.Build.LazyPath {
    for (roc.builder.install_tls.step.dependencies.items) |step| {
        if (step.cast(std.Build.Step.InstallArtifact)) |inst| {
            if (std.mem.eql(u8, inst.artifact.name, "roc")) return inst.artifact.getEmittedBin();
        }
        if (step.cast(std.Build.Step.InstallFile)) |inst| {
            if (inst.dir == .bin and std.mem.eql(u8, inst.dest_rel_path, "roc")) return inst.source;
        }
    }
    // Not configured yet (Zig first fetches lazy dependencies) or gone:
    // this reports which artifacts there are.
    return roc.artifact("roc").getEmittedBin();
}
