import Element

## The keys of a browser: what `Sub.onKey` gives the app (`Element.Key`,
## shared with the terminal).
##
##     subscriptions _ = Sub.onKey Pressed
##
##     update msg model =
##         case msg of
##             Pressed (Char "j") -> ...
##             _ -> (model, Cmd.none)
Browser := [].{
    ## A key (`Element.Key`, shared with the terminal).
    Key : Element.Key

    ## The key the shim describes with these numbers (see `keyCode` in
    ## `shim/browser.mjs`): `code` 0 is a character in `text`, the others the
    ## keys below; `mods` 1 is ctrl, 2 alt. The same codes as the terminal's.
    key_from_host : Str, U64, U64 -> Key
    key_from_host = |text, code, mods| match code {
        0 => match mods {
            1 => Ctrl(text)
            2 => Alt(text)
            _ => Char(text)
        }
        1 => Enter
        2 => Esc
        3 => Backspace
        4 => Delete
        5 => Tab
        6 => BackTab
        7 => Up
        8 => Down
        9 => Left
        10 => Right
        11 => Home
        12 => End
        13 => PageUp
        14 => PageDown
        15 => Insert
        n => F(n.to_i64_wrap() - 100)
    }
}
