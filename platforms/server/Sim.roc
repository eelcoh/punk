import Http

## Simulations: tests that run the app in a world the test controls, as
## ambit's `sim` backend does for Rust apps. The clock only moves when the
## simulation moves it, randomness comes from a seed, the key-value store and
## the database can go down, and requests can run at the same time. The
## app's `simulations` list them; `cargo test` in the app's `server/` runs
## them, each with several seeds, and a failure names the seed that made it.
##
## ```
## simulations : List Simulation
## simulations =
##     [ { name = "a link expires", settings = [], run! = linkExpires! } ]
##
## linkExpires! () =
##     created = Sim.request! (Http.request Post "/links")
##     Sim.equal! 201 created.status
##     Sim.advance! (60 * 60 * 1000)
##     ...
## ```
##
## Outside a simulation (in a running server) these do nothing, and
## `request!` and `together!` answer 500: they are for tests only.
##
## (In this file the arguments are in Roc's order: punk passes the value
## they work on last.)
Sim := [].{
    ## One simulation: its name, the settings the app gets (what its
    ## `Config` decoder reads, as `[("BASE_URL", "https://s.test")]`), and
    ## what it does. Each run gets a new app, an empty key-value store, a
    ## clock at 2023-11-14 22:13:20 UTC and randomness from the seed.
    Simulation : { name : Str, settings : List((Str, Str)), run! : () => {} }

    ## The app answers the request, as it would one from the network: in
    ## punk `Sim.request! req`.
    request! : Http.Request => Http.Response
    request! = |req| request_host!(req.method, req.path, req.query, req.headers, req.body)

    ## The app answers these requests at the same time. Each runs until it
    ## uses an effect (the clock, the store, the database, ...); then the
    ## seed picks which one goes on. A transaction is never interleaved: a
    ## request inside one goes on until it ends. The answers are in the
    ## order of the requests.
    together! : List(Http.Request) => List(Http.Response)
    together! = |reqs| together_host!(reqs)

    ## Moves the clock forward by this many milliseconds.
    advance! : I64 => {}

    ## From now on this part fails: `KvStore` (every call), `KvWrites` (only
    ## `put!` and `delete!`), `Database` (every Postgres query, as
    ## SQLSTATE "08006") or `Documents` (every Mongo call, code "6"). In
    ## punk `Sim.down! Database`.
    down! : [KvStore, KvWrites, Database, Documents] => {}
    down! = |part| down_host!(part_code(part))

    ## The part works again (`up! KvWrites` and `up! KvStore` both bring
    ## the store back).
    up! : [KvStore, KvWrites, Database, Documents] => {}
    up! = |part| up_host!(part_code(part))

    ## The simulation fails unless the two are equal: in punk
    ## `Sim.equal! expected actual`. It goes on either way, so one run
    ## reports all that went wrong.
    equal! : a, a => {} where [a.is_eq : a, a -> Bool]
    equal! = |actual, expected|
        if actual == expected {
            {}
        } else {
            failed_host!("expected ${Str.inspect(expected)}, got ${Str.inspect(actual)}")
        }

    ## The simulation fails, with this message, unless the condition holds:
    ## in punk `Sim.check! "the link is stored" (n == 1)`.
    check! : Bool, Str => {}
    check! = |holds, message|
        if holds {
            {}
        } else {
            failed_host!(message)
        }

    ## The seed of this run: to make something of your own reproducible.
    seed! : () => U64

    part_code : [KvStore, KvWrites, Database, Documents] -> U8
    part_code = |part| match part {
        KvStore => 0
        KvWrites => 1
        Database => 2
        Documents => 3
    }

    ## What the host takes and gives.
    request_host! : Str, Str, Str, List((Str, Str)), List(U8) => Http.Response
    together_host! : List(Http.Request) => List(Http.Response)
    down_host! : U8 => {}
    up_host! : U8 => {}
    failed_host! : Str => {}
}
