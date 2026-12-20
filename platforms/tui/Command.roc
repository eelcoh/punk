import Cmd

## Commands of the program that embeds the app (ADR 0028): typed effects
## that the host's Rust code does, such as scanning a catalog or copying
## files to a device. The app defines each command once, with an encoder
## for its argument and a decoder for its reply; `punk.toml` lists its name
## under `[tui.commands]`, and the host's wiring implements it.
##
##     scan : Command ScanRequest Catalog
##     scan =
##         Command.define "catalog.scan" encodeScanRequest (D.parse catalog)
##
##     update msg model =
##         case msg of
##             Refresh ->
##                 (model, Command.run scan { folder = model.folder } Scanned)
##
##             Scanned (Ok catalog) -> ...
##             Scanned (Err (Failed why)) -> ...
##
## A job (`progress = true` in `punk.toml`) reports progress before its one
## result, runs under a key the app picks, and can be cancelled:
##
##     copy : Command.Job CopyRequest CopyProgress CopyDone
##     copy =
##         Command.job "books.copy" encodeCopy (D.parse progress) (D.parse done)
##
##     Command.start "copy" copy { ids = model.marked } Copying
##     Command.cancel "copy"
##
## gives `Copying (Progress p)` any number of times, then one
## `Copying (Done result)`.
##
## (In this file the arguments are in Roc's order, as in `Cmd.roc`.)
Command(arg, reply) := [Def({ name : Str, encode : arg -> Str, decode : Str -> Try(reply, Str) })].{

    ## Why a command gave no reply: its handler said no (`Failed why`), its
    ## reply didn't decode (`BadReply why`, with the decoder's message), or
    ## the app cancelled the job.
    Error : [Failed(Str), BadReply(Str), Cancelled]

    ## A command that reports progress: `Command.job`.
    Job(arg, progress, done) : { name : Str, encode : arg -> Str, progress : Str -> Try(progress, Str), done : Str -> Try(done, Str) }

    ## What a job sends the app: progress, any number of times, then its
    ## one result.
    Update(progress, done) : [Progress(progress), Done(Try(done, Command.Error))]

    ## A command: its name in `punk.toml`, how its argument is written, and
    ## how its reply is read. Both are JSON text.
    define : (Str -> Try(reply, Str)), Str, (arg -> Str) -> Command(arg, reply)
    define = |decode, name, encode| Def({ name, encode, decode })

    ## A job: like `define`, with a decoder for its progress messages.
    job : (Str -> Try(done, Str)), Str, (arg -> Str), (Str -> Try(progress, Str)) -> Command.Job(arg, progress, done)
    job = |done, name, encode, progress| { name, encode, progress, done }

    ## Run the command with this argument; the reply comes as a message.
    run : (Try(reply, Command.Error) -> msg), Command(arg, reply), arg -> Cmd(msg)
    run = |to_msg, command, arg| match command {
        Def(c) => Cmd.work(
            c.name,
            (c.encode)(arg),
            "",
            |phase, text| if phase == Cmd.phase_progress Skip else Msg(to_msg(result(phase, text, c.decode))),
        )
    }

    ## Start the job under `key`, the app's own name for it. A job that runs
    ## under that key already is cancelled, and nothing more of it reaches
    ## the app, not even its `Done`.
    start : (Command.Update(progress, done) -> msg), Str, Command.Job(arg, progress, done), arg -> Cmd(msg)
    start = |to_msg, key, j, arg| Cmd.work(
        j.name,
        (j.encode)(arg),
        if key == "" " " else key,
        |phase, text| if phase == Cmd.phase_progress
            match (j.progress)(text) {
                Ok(p) => Msg(to_msg(Progress(p)))
                # Progress that doesn't decode is dropped: the result still comes.
                Err(_) => Skip
            }
        else
            Msg(to_msg(Done(result(phase, text, j.done)))),
    )

    ## Cancel the job running under `key`: the app gets its
    ## `Done (Err Cancelled)` at once and nothing after it; the host's
    ## handler sees that it was cancelled at its next check. Nothing happens
    ## when no job runs under that key.
    cancel : Str -> Cmd(msg)
    cancel = |key| Cmd.cancel(if key == "" " " else key)

    result : U8, Str, (Str -> Try(a, Str)) -> Try(a, Command.Error)
    result = |phase, text, decode| if phase == Cmd.phase_done
        match decode(text) {
            Ok(value) => Ok(value)
            Err(why) => Err(BadReply(why))
        }
    else if phase == Cmd.phase_cancelled
        Err(Cancelled)
    else
        Err(Failed(text))
}
