const runTimeout = 5_000;
const loadTimeout = 30_000;

export function createRunner() {
  let worker;
  let pending;

  function finish(result) {
    const active = pending;
    pending = undefined;
    if (!active) return;
    clearTimeout(active.timer);
    active.resolve(result);
  }

  function terminate() {
    worker?.terminate();
    worker = undefined;
  }

  function interrupt() {
    terminate();
    finish({ cancelled: true });
  }

  function fail(message) {
    terminate();
    finish({ diagnostic: { message } });
  }

  function run({ source, values }, onPhase = () => {}) {
    if (pending) interrupt();
    return new Promise(resolve => {
      const active = { resolve, timer: undefined };
      pending = active;
      try {
        onPhase("load");
        if (pending !== active) return;
        worker ??= new Worker(new URL("worker.mjs", import.meta.url), { type: "module" });
        const current = worker;
        current.onmessage = ({ data }) => {
          if (worker !== current || pending !== active) return;
          if (data.phase === "run") {
            clearTimeout(active.timer);
            // Synchronous Wasm blocks the worker's own timers.
            active.timer = setTimeout(() => fail("Evaluation exceeded 5 seconds. Run again to retry."), runTimeout);
            onPhase("run");
            return;
          }
          if (data.failed) terminate();
          finish(data);
        };
        current.onerror = () => {
          if (worker === current && pending === active) fail("Could not load the evaluator. Run again to retry.");
        };
        active.timer = setTimeout(() => fail("Loading the evaluator exceeded 30 seconds. Run again to retry."), loadTimeout);
        current.postMessage({ source, values });
      } catch (error) {
        fail(error.message);
      }
    });
  }

  return { run, interrupt, reset: interrupt };
}
