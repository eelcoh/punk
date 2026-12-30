platform ""
    requires {
        [Settings : settings] for main : {
            settings : Config.Decoder(settings),
            handle! : settings, Http.Request => Http.Response,
        },
        simulations : List(Sim.Simulation),
        punk__expects : List(Sim.Simulation),
    }
    exposes [Http, Need, HttpClient, Clock, Random, Kv, Config, Secret, Time, Uuid, Log, Postgres, Sql, Row, Db, Mongo, Bson, Doc, Filter, Update, Sim]
    packages {}
    provides {
        "roc_check_settings": check_settings_for_host!,
        "roc_handle": handle_for_host!,
        "roc_simulations": simulations_for_host!,
        "roc_simulate": simulate_for_host!,
        "roc_expects": expects_for_host!,
        "roc_expect": expect_for_host!,
    }
    hosted {
        "roc_clock_now": Clock.now!,
        "roc_config_settings": Startup.settings_host!,
        "roc_http_send": HttpClient.send_host!,
        "roc_http_send_with_secrets": HttpClient.send_with_secrets_host!,
        "roc_kv_delete": Kv.delete!,
        "roc_kv_get": Kv.get_host!,
        "roc_kv_put": Kv.put!,
        "roc_log_error": Log.error!,
        "roc_log_info": Log.info!,
        "roc_log_warn": Log.warn!,
        "roc_mongo_begin": Mongo.begin_host!,
        "roc_mongo_commit": Mongo.commit_host!,
        "roc_mongo_rollback": Mongo.rollback_host!,
        "roc_mongo_run": Mongo.run_host!,
        "roc_pg_begin": Postgres.begin_host!,
        "roc_pg_commit": Postgres.commit_host!,
        "roc_pg_rollback": Postgres.rollback_host!,
        "roc_pg_run": Postgres.run_host!,
        "roc_random_u64": Random.u64!,
        "roc_secret_sign_hmac_sha256": Secret.sign_hmac_sha256_host!,
        "roc_secret_verify_hmac_sha256": Secret.verify_hmac_sha256_host!,
        "roc_sim_advance": Sim.advance!,
        "roc_sim_down": Sim.down_host!,
        "roc_sim_failed": Sim.failed_host!,
        "roc_sim_http_reply": Sim.http_reply_host!,
        "roc_sim_has_secret_header": Sim.has_secret_header_host!,
        "roc_sim_migrate": Sim.migrate!,
        "roc_sim_request": Sim.request_host!,
        "roc_sim_seed": Sim.seed!,
        "roc_sim_sent_to": Sim.sent_to_host!,
        "roc_sim_signed_token": Sim.signed_token!,
        "roc_sim_sql": Sim.sql!,
        "roc_sim_together": Sim.together_host!,
        "roc_sim_up": Sim.up_host!,
    }
    targets: {
        inputs_dir: "targets/",
        x64glibc: { inputs: [app], output: Archive },
        arm64glibc: { inputs: [app], output: Archive },
        x64musl: { inputs: [app], output: Archive },
        arm64musl: { inputs: [app], output: Archive },
        x64mac: { inputs: [app], output: Archive },
        arm64mac: { inputs: [app], output: Archive },
        x64v1elf: { inputs: [app], output: Archive },
    }

import Http
import Need
import HttpClient
import Clock
import Config
import Db
import Kv
import Log
import Mongo
import Bson
import Doc
import Filter
import Update
import Postgres
import Random
import Row
import Secret
import Sim
import Sql
import Startup
import Time
import Uuid

## Called by the host once, when the server starts: the app's settings
## decoder on the settings the wiring gives. Empty when they fit; otherwise
## one line for each setting that is missing or wrong, and the host doesn't
## start.
check_settings_for_host! : {} => Str
check_settings_for_host! = |{}|
    match Startup.decode!(main.settings) {
        Ok(_) => ""
        Err(problems) => problems
    }

## Called by the host for each request, with the request in pieces that are
## easy to hand over through the C ABI. The settings are decoded again, for
## this request only: a value of the app's type is never shared between the
## host's threads. They fit, since the host checked them at the start.
handle_for_host! : Str, Str, Str, List((Str, Str)), List(U8) => Http.Response
handle_for_host! = |method, path, query, headers, body|
    match Startup.decode!(main.settings) {
        Ok(settings) => (main.handle!)(settings, { method, path, query, headers, body })
        Err(_) => { status: 500, headers: [], body: Str.to_utf8("bad settings\n") }
    }

## Called by the host's simulation runner (`punk_server::sim`): the name and
## settings of each of the app's simulations, in order. An app without
## `simulations` has none (punk adds an empty list).
simulations_for_host! : {} => List({ name : Str, settings : List((Str, Str)) })
simulations_for_host! = |{}|
    List.map(simulations, |s| { name: s.name, settings: s.settings })

## Called by the runner to run simulation number `index` once, on a new app
## with the simulated world set up by the host.
simulate_for_host! : U64 => {}
simulate_for_host! = |index|
    match List.get(simulations, index) {
        Ok(s) => (s.run!)()
        Err(_) => {}
    }

## Called by the runner: the name and settings of each of the app's `expect!`
## tests, in order (punk writes them as `punk__expects`).
expects_for_host! : {} => List({ name : Str, settings : List((Str, Str)) })
expects_for_host! = |{}|
    List.map(punk__expects, |s| { name: s.name, settings: s.settings })

## Called by the runner to run `expect!` test number `index`, on a new app
## with the simulated world set up by the host.
expect_for_host! : U64 => {}
expect_for_host! = |index|
    match List.get(punk__expects, index) {
        Ok(s) => (s.run!)()
        Err(_) => {}
    }
