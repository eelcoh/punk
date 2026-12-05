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
demonstrator needs no browser imports. The host owns the event and the
displayed state, and the Punk app calculates the next value. The host catches
a failed call, displays the error and disables further events.

For the tutorial's separate editable examples, build `browser-runner` as
well and run `node docs/tutorial/browser/check.mjs` to check both Wasm paths.
