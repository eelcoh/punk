import Cmd

## Text for the clipboard (ADR 0030, amendment), for a "Copy" button. Needs
## `clipboard = true` under `[capabilities]` in `punk.toml`.
##
##     update msg model =
##         case msg of
##             Copy -> ( model, Clipboard.write Copied model.link )
##             Copied (Ok _) -> ( { model | note = "Copied" }, Cmd.none )
##             Copied (Err Clipboard.Unavailable) -> ...
##
## Ask for it in the `update` for the click itself. The browser refuses it
## without a click or a key press just before, on a page that isn't secure
## (`https:` or localhost), and when the page doesn't have the focus. So
## keep the text on the page too, for a person to select.
##
## An app can't read the clipboard: it may hold a password.
##
## (In this file the arguments are in Roc's order: punk passes the value a
## function works on last, so `Clipboard.write Copied text` is
## `write(text, Copied)` here.)
Clipboard := [].{

    ## Why the text isn't on the clipboard: the browser refused.
    Error : [Unavailable]

    ## Put `text` on the clipboard, in place of what was there.
    write : Str, (Try({}, Clipboard.Error) -> msg) -> Cmd(msg)
    write = |text, to_msg| Cmd.ask(15, [text], |outcome, _, _| to_msg(if outcome == 0 Ok({}) else Err(Unavailable)))
}
