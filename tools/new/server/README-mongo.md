# @app@

A JSON API in [punk-lang](https://github.com/eelcoh/punk), with MongoDB.
The entry point is `src/Main.punk`. `punk check --schema` generates
`src/mongo.json` and `.punk/capabilities.json`. The Rust host in `.punk/host/`
wires up MongoDB, the listener, and app settings.

## Run it

You need Rust (<https://rustup.rs>) and MongoDB (a replica set if you use transactions).
With Docker:

```
docker run -d --name mongo -p 27017:27017 mongo:7 --replSet rs0 --bind_ip_all
docker exec mongo mongosh --quiet --eval 'rs.initiate({_id: "rs0", members: [{_id: 0, host: "localhost:27017"}]})'
punk run
```

and in another terminal:

```
curl localhost:8080/hello
```

Without settings the server uses `mongodb://localhost:27017` and the database `@app@`.
Elsewhere, set `MONGO_URL`, `MONGO_DATABASE` and `PORT`.

## Settings

The app's own settings (a base URL, an API key) are environment variables. `src/Main.punk` says
which ones it needs and what type each one is, with its `settings` decoder:

```
type alias Settings =
    { apiKey : Secret
    }

settings : Config.Decoder Settings
settings =
    Config.map (fn apiKey = { apiKey = apiKey }) (Config.secret "API_KEY")
```

and `.punk/host/src/lib.rs` lists their names in `SETTINGS`: the server lets the app read those
and no other environment variables. A setting that is missing or doesn't fit stops the server
when it starts, with a message for each one. A `Secret` can't be turned into text, so it can't
end up in a log or a response.

Use `punk run -- Ada` to pass startup arguments to the app. Include
`Config.arguments` in its settings decoder to pass the list to `handle!`.
The built executable accepts those arguments directly as in `./build/@app@ Ada`.

## In a container

`Dockerfile` builds the server as one static program on an image with nothing else in it
(distroless, as a user without rights). The database runs elsewhere: give the container its
URL.

```
docker build -t @app@ .
docker run --rm -p 8080:8080 \
    -e MONGO_URL='mongodb+srv://user:...@cluster.example.com/' \
    -e MONGO_DATABASE='@app@' \
    @app@
```

A database that isn't on the same computer gets TLS, and its certificate is checked against
the authorities browsers trust. Add `tlsCAFile=/certs/ca.pem` to the URL (and
`-v "$PWD/certs:/certs:ro"`) for a database with a certificate authority of its own, or
`tls=false` for one on a private network without TLS.

## Change it

```
punk fmt src/Main.punk
punk check src/Main.punk                # fix the first problem, repeat
punk check --schema src/Main.punk       # after changing a collection: updates mongo.json
punk test                               # API tests and simulations with PUNK_TEST_MONGO
punk build                              # build/@app@
```

The tests are in `src/Main.punk`, in punk itself. `expect` tests the pure functions (`punk test
src/Main.punk` runs them). `expect! "name"` sends requests to the app, on a database of its own,
with `Sim.request!` and checks the answers with `Sim.equal!` and `Sim.check!`. `simulations` go
further: a world the test controls, with `Sim.together!` (requests at the same time),
`Sim.advance!` (the clock) and `Sim.down!`/`Sim.up!` (outages), each run with 20 seeds.
`punk test` runs the `expect!` tests and simulations through `.punk/host/tests/punk.rs`. Use
`PUNK_ONLY=<part of a name>` to select tests. If a simulation fails, use
`PUNK_SIM_SEED=<seed> punk test` to replay the reported seed.

The server applies `src/mongo.json` (collections, indexes, and validators) when it starts.

`AGENTS.md` is for coding agents, and `.claude/skills/` has punk's skills.

## Host probes

The host reserves `/livez` and `/readyz` before the app router. Both return
an empty body: liveness is 200 while the listener answers, and readiness
is 503 during startup, then 200 when settings and secrets are loaded,
migrations are complete, and every declared database answers a ping.
Database failures make readiness 503; recovery restores 200 without a
restart. Results are shared across workers for one second, including
failures, so probe bursts do not flood the database. While startup is
pending, all app paths return an empty 503. Startup errors still terminate
the process with the original error.

Change the paths in `punk.toml`, then run `punk check --schema` and rebuild:

```toml
[server]
liveness = "/health/live"
readiness = "/health/ready"
```

Paths must differ and be absolute, without escapes, empty segments, query
or fragment. `punk check` reports P507 for explicit literal route patterns
or path comparisons that collide. Dynamic routes and catch-all branches
are allowed, but never receive the host's reserved paths. The same probes
work in containers and on Hermit. Configure the orchestrator's HTTP probes;
the distroless image has no shell or HTTP client for a Docker HEALTHCHECK.
