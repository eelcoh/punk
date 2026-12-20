import Cmd

## The files the app may read: those in the folder the wiring gave it (its
## `folder`), and nothing outside it. Paths are relative to that folder, with
## `/` between the parts (`"books/library.json"`); `..` is refused.
##
##     File.read "library.json" Loaded
##
## gives `Loaded (Ok text)` or `Loaded (Err why)` later, as a message. The
## reading happens off the screen's thread.
File := [].{
    ## The file's text (it must be UTF-8).
    read : (Try(Str, Str) -> msg), Str -> Cmd(msg)
    read = |to_msg, path| Cmd.work(":read", path, "", |phase, text| answer(phase, text, |r| to_msg(r)))

    ## The names in a folder (`""` is the app's folder itself), sorted.
    ## Folders end in `/`.
    list : (Try(List(Str), Str) -> msg), Str -> Cmd(msg)
    list = |to_msg, path| Cmd.work(
        ":list",
        path,
        "",
        |phase, text| answer(phase, text, |r| to_msg(Try.map_ok(r, |names| if names == "" [] else Str.split_on(names, "\n")))),
    )

    ## The message for an answer: the text, or why it failed.
    answer : U8, Str, (Try(Str, Str) -> msg) -> [Msg(msg), Skip]
    answer = |phase, text, to_msg| if phase == Cmd.phase_done Msg(to_msg(Ok(text))) else if phase == Cmd.phase_progress Skip else Msg(to_msg(Err(text)))
}
