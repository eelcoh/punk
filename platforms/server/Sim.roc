import Http
import HttpClient

## Tests with effects (`expect!`) and simulations: tests that run the app
## in a world the test controls, as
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
## An `expect!` test is the same, run once (with seed 1): in punk
##
## ```
## expect! "a link can be read back"
##     created = Sim.request! (Http.request Post "/links")
##     Sim.equal! 201 created.status
## ```
##
## next to the code it tests. Its settings are the app's `testSettings`
## (none when there is no such value); punk gives the platform the app's
## `expect!` tests as the list `punk__expects`.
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
    ## SQLSTATE "08006"), `Documents` (every Mongo call, code "6") or
    ## `HttpClient` (every outbound HTTP request, code "network"). In
    ## punk `Sim.down! Database`.
    down! : [KvStore, KvWrites, Database, Documents, HttpClient] => {}
    down! = |part| down_host!(part_code(part))

    ## The part works again (`up! KvWrites` and `up! KvStore` both bring
    ## the store back).
    up! : [KvStore, KvWrites, Database, Documents, HttpClient] => {}
    up! = |part| up_host!(part_code(part))

    ## Registers a simulated outbound HTTP response for `method` and `url`,
    ## returned whenever the app calls `HttpClient` with that method and URL.
    ## The response comes first here so punk writes
    ## `Sim.httpReply! Get "https://api.example.com/health" response`.
    http_reply! : Http.Response, Http.Method, Str => {}
    http_reply! = |response, how, url|
        http_reply_host!(method_text(how), url, response.status, response.headers, response.body)

    ## Whether the last stubbed outbound request had this secret header.
    ## In punk: `Sim.hasSecretHeader! Get "https://api.example.com" "Authorization"`.
    has_secret_header! : Str, Http.Method, Str => Bool
    has_secret_header! = |name, how, url| has_secret_header_host!(method_text(how), url, name) == 1

    ## The requests the app sent to this method and URL since the start of
    ## the test, oldest first: what it gave `HttpClient`, so a test can
    ## compare them. In punk `Sim.sentTo! Post "https://api.example.com/mail"`.
    ##
    ## The URL has to be the same text, with its query. A request counts
    ## when the app tried to send it, also without a `Sim.httpReply!` or
    ## during `Sim.down! HttpClient`, so an empty list means that nothing
    ## went out. A secret header comes last, with its name and no value: a
    ## `Secret` can't become text here either.
    sent_to! : Str, Http.Method => List(HttpClient.Request)
    sent_to! = |url, how| List.map(
        sent_to_host!(method_text(how), url),
        |sent| { method: how, url, headers: sent.headers, body: sent.body },
    )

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

    ## Brings the database to this version of the app's `schema.sql`, and
    ## no further, until the next request: a request always brings it to
    ## the last version, as the app is written for that one. Without it,
    ## the database has every version as soon as the test uses it. To test
    ## a migration: `Sim.migrate! 3`, rows as they were then (`Sim.sql!`),
    ## then a request shows them as the app sees them now. A database can't
    ## go back to an earlier version.
    migrate! : I64 => {}

    ## Runs this SQL on the database as the owner of its tables, past their
    ## policies: rows as they were before a migration, or rows of another
    ## user. In punk `Sim.sql! "INSERT INTO notes (id, title) VALUES (...)"`.
    sql! : Str => {}

    ## A JSON Web Token (HS256) with these claims, signed with this key:
    ## what an app that checks tokens with `Secret.verifyHmacSha256!` (or
    ## the `jwt` package) takes. In punk
    ## `Sim.signedToken! key "{\"sub\": \"ada\", \"exp\": 1700003600}"`.
    ## The test gives the app the same key in its settings. The MAC is
    ## computed as `Secret.signHmacSha256!` does, but with a key of any
    ## length, so a test can also make a token with a key the app refuses.
    signed_token! : Str, Str => Str

    part_code : [KvStore, KvWrites, Database, Documents, HttpClient] -> U8
    part_code = |part| match part {
        KvStore => 0
        KvWrites => 1
        Database => 2
        Documents => 3
        HttpClient => 4
    }

    method_text : Http.Method -> Str
    method_text = |how| match how {
        Get => "GET"
        Head => "HEAD"
        Post => "POST"
        Put => "PUT"
        Patch => "PATCH"
        Delete => "DELETE"
        Options => "OPTIONS"
        Other(other) => other
    }

    ## What the host takes and gives.
    request_host! : Str, Str, Str, List((Str, Str)), List(U8) => Http.Response
    together_host! : List(Http.Request) => List(Http.Response)
    down_host! : U8 => {}
    up_host! : U8 => {}
    failed_host! : Str => {}
    http_reply_host! : Str, Str, U16, List((Str, Str)), List(U8) => {}
    has_secret_header_host! : Str, Str, Str => U8
    sent_to_host! : Str, Str => List({ body : List(U8), headers : List((Str, Str)) })
}
