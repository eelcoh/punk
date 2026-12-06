# Browser counter

Build the example from the repository root with the Zig version in
`build.zig.zon`.

```sh
zig build browser-counter -Doptimize=ReleaseSafe -Dcpu=baseline
python3 -m http.server 8000 --directory zig-out/browser-counter
```

To reuse an installed compiler, run
`PUNK="$(command -v punk)" zig build browser-counter` instead.

Open `http://localhost:8000` and click **Add one**. The host calls `update`
with a JavaScript BigInt, matching the Wasm i64 parameter and result. The
JavaScript adapter owns the event and the displayed state. The Zig host is
part of the spike described in [ADR 0007](../../docs/adr/0007-browser-webassembly.md).
A crash reports its message through the `env.report_error` import before the
failed call ends. The adapter displays the error and disables further events.

For the tutorial's editable examples, follow the
[website build instructions](../../docs/site/README.md). The site build
compares both Wasm paths with native compiled examples.
