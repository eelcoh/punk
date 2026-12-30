# A web page that loads data

This page makes a web page: a bookshelf that loads its books over HTTP,
gives each book its own address, and remembers which books you have read.
It needs `punk` from [Install punk on a Mac](install.md), Python 3 to serve
the page, and a browser.

```sh
punk new browser bookshelf
cd bookshelf
punk build
python3 -m http.server 8000 --directory build
```

Open <http://localhost:8000>. The new app is a small form. Like the other
apps, it is a git repository with `AGENTS.md` and the skills. You write
`src/Main.punk`.

The whole app of this page is
[`examples/tutorial/bookshelf/src/Main.punk`](https://github.com/eelcoh/punk/blob/main/examples/tutorial/bookshelf/src/Main.punk).
Copy its `punk.toml` and its `api/` folder too: the books, as JSON files
the page loads from its own server.

A browser app is built like the [terminal app](tui.md): a model, messages,
`update`, `view` and `subscriptions`, with the same `Element` layout. There
is no HTML: punk's fixed shim draws the `Element` tree in the page, and every
string is text.

## What the page may do

```toml
{{#include ../../../examples/tutorial/bookshelf/punk.toml}}
```

The page may only call its own origin (`"self"`) and keep data in the
browser's storage. The compiler holds the code to that (rule P501): a
request to another origin, or a use of `Storage` without `storage = true`,
does not build. `punk build` writes the same origins into the page's
Content-Security-Policy, and the shim checks each request again before it
sends it.

## The model

```punk
{{#include ../../../examples/tutorial/bookshelf/src/Main.punk:model}}
```

The books and a book's details are `WebData`: data that comes over HTTP is
`NotAsked`, `Loading`, a `Failure` with an `Http.Error`, or a `Success`.
That is one field per piece of data, not a value plus "is loading" and
"error" flags that can disagree. `Page` is where the reader is.

## Loading over HTTP

```punk
{{#include ../../../examples/tutorial/bookshelf/src/Main.punk:load}}
```

`init` starts with the books `Loading` and asks for them with `Http.get`:
the answer comes back as a `GotBooks` message with the `WebData`. The
JSON decoders are Elm's; `Http.expectJson` takes `D.parse decoder`. At the
same time `init` asks the storage which books were read.

## Routes

```punk
{{#include ../../../examples/tutorial/bookshelf/src/Main.punk:routes}}
```

Each book has its own address: `#/books/3`, the URL's fragment.
`Nav.onFragment Route` sends the fragment when the page starts and every
time it changes, also through the back button or an address typed in.
`pageOf` reads it with a `case` on its parts; anything else is
`NotFound`.

A page that looks different on a phone listens to the size of its window in
the same way. `Viewport.onResize Resized` sends `{ width, height }` when the
page starts and after every change; keep the width in the model, and let the
view choose: `if model.width < 600 then ...`.

## Update

```punk
{{#include ../../../examples/tutorial/bookshelf/src/Main.punk:update}}
```

- **A route** to a book loads its details and scrolls to the top. The page
  doesn't fetch anything itself: `Open` only changes the address with
  `Nav.push`, and the `Route` that follows loads the book. So a link,
  the back button and a typed address all go the same way.
- **A tick** changes the list of books read and saves it with
  `Storage.set`, as JSON text. The answer says if it was saved:
  `TooLarge` past the storage's limits, `Unavailable` when the browser
  doesn't store anything for the page.
- **What the storage holds** is input like any other: `readFrom` decodes
  it, and an old or broken value is an empty list.

## View

```punk
{{#include ../../../examples/tutorial/bookshelf/src/Main.punk:view}}
```

The view shows each `WebData` with a `case` on its four states, so the
compiler makes you say what the page shows while it loads and when it
fails. `Http.errorText` is a sentence for the reader. A link is a button
whose message changes the address.

`Input.radioRow` is a choice of one: each `Input.option` has a value of your
own type and what the reader sees, and `Show` gets the value they chose. The
page draws the browser's own radio buttons, so Tab enters the group, the
arrows choose, and a screen reader says what the choice is about: the label,
also when it is hidden.

`Region.mainContent` and `Region.heading` change nothing you see. They tell a
screen reader what the page is about and which headings it has, so that its
user can go straight there.

## Tests

```punk
{{#include ../../../examples/tutorial/bookshelf/src/Main.punk:tests}}
```

The routes and the storage's decoding are plain functions, so `expect`
tests them without a browser. Then build and serve the page with its books
next to it:

```sh
punk test
punk build
cp -R api build/
python3 -m http.server 8000 --directory build
```

Tick a book, open it, go back with the browser's back button, and load the
page again: the tick is still there. `build/` is what you put online, on
any static host; `build/_headers` has the page's policy as HTTP headers for
Netlify and Cloudflare Pages.

```sh
git add -A
git commit -m "A bookshelf"
```

## Next

- **Your own API.** The [JSON API for notes](notes-api.md) is a punk server.
  Put its origin in `allow`, or serve the page from it, and the bookshelf
  loads real data.
- **Search.** Add a `Str` to the model and an `Input.text`, and show only
  the books whose title contains it.
