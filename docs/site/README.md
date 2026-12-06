# punk-lang website

The homepage is plain HTML and CSS. A small punk app renders the featured
program and its output into the page at build time. GitHub Pages serves the
result alongside the mdBook tutorial.

## Build locally

With a published punk-lang release, mdBook 0.4.52, Node.js, Python 3.9 or
later, and the Zig version in `build.zig.zon`, run from the repository root.
The browser runner takes its JSON sources from the installed v0.1.8 release.

```sh
zig build browser-runner -Doptimize=ReleaseSmall \
    -Dbrowser-json-source="$HOME/.punk/versions/v0.1.8/packages/json"
PUNK="$(command -v punk)" zig build browser-counter
sh docs/site/build.sh
python3 -m http.server --bind 127.0.0.1 --directory docs/tutorial/book
```

Open <http://localhost:8000/>. Set `PUNK` or `MDBOOK` to use a compiler or
mdBook outside your `PATH`. The site build compares browser results with
compiled examples. Set `PUNK_PARITY` to use a separate native compiler for
that check, as CI does to test the checkout while rendering the homepage
with the published version.

## Update content

- Edit `index.html` and `site.css` to change the homepage. The palette and
  tutorial theme live in `docs/tutorial/theme/workbench.css`.
- Edit `examples/hello/src/Main.punk` and its golden outputs to change the
  example. The build checks both the default and named greetings in
  `punk run` and in the built executable. The homepage uses the named
  command supported by the installed version.
- Keep the install command in the root `README.md` and the tutorial
  installation chapter in sync. The build takes the command from the
  README and checks it against the tutorial.
- Update the language reference through `src/punk/gen_llms.py`. The site
  renders it at `reference.html` and publishes the original at `llms.txt`.
- Format Punk examples with `punk fmt` and label their code fences `punk`.
  The site build registers Punk with mdBook's highlighter, which the homepage
  also uses.

The docs workflow assembles and checks the same tree for pull requests.
It publishes from `main` through the repository's existing GitHub Pages
workflow. Tutorial chapters keep their existing URLs. The tutorial starts
at `introduction.html`.
