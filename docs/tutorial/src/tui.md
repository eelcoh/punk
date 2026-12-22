# A shopping list in the terminal

This page makes a terminal app: a shopping list you add to, tick off and
clean up with the keyboard. It needs what you installed for the
[JSON API](install.md) except Postgres.

```sh
punk new tui shopping
cd shopping
punk run
```

The new app is a counter: it counts the keys you press and adds ten every
second. `p` pauses the clock and `q` quits. Like the server, it is a git
repository with `AGENTS.md` and the skills. You write `src/Main.punk`.
The generated Rust host lives in `.punk/host/`.

The whole app of this page is
[`examples/tutorial/shopping/src/Main.punk`](https://github.com/eelcoh/punk/blob/main/examples/tutorial/shopping/src/Main.punk).
Keep `module Main exposing (Model, Msg, main)` from the scaffold and copy
its `Platform` imports from the shopping example. Set `clock = false`
in `punk.toml` because the list has no timer. Replace the counter's
definitions with the parts below, in order.

## The Elm architecture

A terminal app is built the way Elm builds a web page:

- a **model**: everything the app knows, as one value;
- **messages**: what can happen, such as a key press;
- **`update`**: given a message and the model, the next model (and
  commands, such as quitting);
- **`view`**: given the model, what the screen shows;
- **`subscriptions`**: which events the app wants: keys, a timer, a paste.

The platform owns the loop. It draws the `view` of the model, waits for an
event the app subscribed to, calls `update`, and draws again. Nothing else
changes the model, so the screen is always the view of the current model.

## The model

```punk
{{#include ../../../examples/tutorial/shopping/src/Main.punk:model}}
```

The module exposes `Model`, `Msg` and `main` for the TUI host. `main`
collects the four parts of the app in a record.

`Mode` is a custom type: either the app is browsing the list, or the user
is typing the name of a new item, and then the model holds what they typed
so far. There is no separate "is adding" flag that could disagree with the
name.

The messages are what can happen: a key press, `Pressed Tui.Key` (a
character such as `Char "a"`, or a key such as `Enter`, `Esc`, `Up`), and
three that come from the text input the name is typed in: `Typed` with
the text so far, `Added` when Enter is pressed in it, and `StoppedAdding`
for Esc.

## Update

```punk
{{#include ../../../examples/tutorial/shopping/src/Main.punk:update}}
```

`update` asks which mode the app is in. While browsing, a key goes to
`browse`: `a` switches to adding and returns the command
`Cmd.focus "new-item"`, which puts the keyboard in the text input. While
adding, the input has the keys: it edits the text (letters, Backspace,
Left and Right) and reports it as `Typed name`, and `inputKey` turns Enter
and Esc into `Added` and `StoppedAdding`. That is why `q` quits while
browsing, but is just a letter in the name while adding. `case` must cover
every case: leave out `_ -> (model, Cmd.none)` and the compiler says which
keys are missing.

Each branch returns the next model and a command. `Cmd.none` does nothing;
`Cmd.quit` ends the app and gives the terminal back; `Cmd.blur` takes the
keyboard out of the input again.

## Changing the list

```punk
{{#include ../../../examples/tutorial/shopping/src/Main.punk:changes}}
```

These are plain functions from a model to a model: no effects, so easy to
read and to test. `{ model | items = items }` is a copy of the model with
other items, as in Elm. `select` keeps the selection inside the list, so
`d` on the last item, or `↑` on the first, can't select nothing.

## The view

```punk
{{#include ../../../examples/tutorial/shopping/src/Main.punk:view}}
```

A view is a value: an `Element Msg`, built with the same functions as
elm-ui's. `Element.column` puts elements above each other, `Element.row`
beside each other, and `Element.el` wraps one element in attributes: a
width and a height (`Element.fill` takes what is left), a frame with a
title (`Border.width 1`, `Border.title`), colours (`Font.color`,
`Background.color`). Colours adapt to the terminal (truecolor, 256 or 16)
and are turned off when `NO_COLOR` is set and non-empty, keeping bold,
underline, dim and reversed focus. Lengths are pixels: the terminal draws 8 px as a
column and 16 px as a row. A column with `Element.scrollbarY` scrolls, and
keeps its `Element.inView` child in sight: here the selected item.

Text in an element that fills its parent wraps like a paragraph, so spaces
at its start go; the item lines put their indent in an `Element.row`.

The title of the frame counts what is left to get, and the bottom line
shows either the keys or the text input. `Input.text` is elm-ui's: it shows
`text` and reports a change with `onChange`; `Element.id "new-item"` is the
name `Cmd.focus` uses, and `Events.onKey inputKey` gets the keys that are
not text. Everything on the screen comes from the model, so it can't go
stale.

## Run it

```sh
punk check src/Main.punk
punk run
```

Press `a`, type `milk`, Enter; `a`, `bread`, Enter. Space ticks off the
selected item, `d` deletes it, `↑` and `↓` move, `q` quits.

## Test it

The functions that change the list are pure, so they are tested right next
to them:

```punk
{{#include ../../../examples/tutorial/shopping/src/Main.punk:tests}}
```

```sh
punk test src/Main.punk
```

`empty` is the model `init` starts with. The keys and the screen are tested
by `.punk/host/tests/sim.rs`, which sends keys to the app on a simulated
terminal and checks the screen text. The tutorial's
[tests](https://github.com/eelcoh/punk/blob/main/examples/tutorial/shopping/.punk/host/tests/sim.rs)
add items, tick them off and delete them, for example:

```rust
#[test]
fn space_ticks_off_the_selected_item() {
    let mut sim = start();
    add(&mut sim, "milk");
    add(&mut sim, "bread");
    // The new item is selected; Up goes to milk.
    sim.key(KeyCode::Up).key(' ');
    assert_eq!(items(&sim), ["✓ milk", "  bread"]);
    assert!(sim.screen().contains("1 to get"));
}
```

Replace the counter's tests with those, then:

```sh
punk test
git add -A
git commit -m "A shopping list"
```

## Next

- **Ask the host.** [The next page](tui-commands.md) builds an app whose
  slow work (reading a catalog, copying files) is done by the program that
  runs it, with progress and a way to stop it.
- **Keep the list.** The platform can read and write files in one folder
  that the Rust program gives the app (`File` in the platform, and the
  folder in `.punk/host/src/lib.rs`). [`examples/library`](https://github.com/eelcoh/punk/tree/main/examples/library)
  reads its books that way.
- **Search.** Add a mode `Searching Str`, and show only the items whose
  name contains it: one more case in `update`, one more filter in `view`.
