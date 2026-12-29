#!/bin/sh
# Container smoke tests for `punk new server --db postgres` and `--db mongo`.
#
# Scaffolds each app, adds a small health/create/read API, builds the unmodified
# generated Dockerfile against a packed archive of this checkout, checks that
# the image runs as non-root and contains no shell (reporting image size), and
# runs HTTP smoke tests against Postgres and MongoDB containers on an isolated
# Docker network.
#
# Run from the repo root after `zig build` and `sh test/setup.sh`. Needs docker
# curl, and openssl.
set -eu

root=$(pwd)
punk="$root/zig-out/bin/punk"
test -x "$punk" || { echo "container.sh: run 'zig build' first" >&2; exit 1; }
command -v docker > /dev/null 2>&1 || { echo "container.sh: docker is required" >&2; exit 1; }
command -v curl > /dev/null 2>&1 || { echo "container.sh: curl is required" >&2; exit 1; }
command -v openssl > /dev/null 2>&1 || { echo "container.sh: openssl is required" >&2; exit 1; }
git -C "$root" describe --tags --abbrev=0 > /dev/null 2>&1 || {
    echo "container.sh: git tag history is required (run 'git fetch --tags --unshallow' on shallow clones)" >&2
    exit 1
}

. "$root/test/lib/container-helpers.sh"

run_id="$$"
net="punk-container-$run_id"
pg_db="punk-pg-db-$run_id"
pg_app="punk-pg-app-$run_id"
pg_image="punk-ci-pg-smoke:$run_id"
pg_build_image="punk-ci-pg-smoke-build:$run_id"
mongo_db="punk-mongo-db-$run_id"
mongo_app="punk-mongo-app-$run_id"
mongo_image="punk-ci-mongo-smoke:$run_id"
work=$(mktemp -d)
archive=""

cleanup() {
    docker rm -f "$pg_app" "$pg_db" "$mongo_app" "$mongo_db" > /dev/null 2>&1 || true
    docker network rm "$net" > /dev/null 2>&1 || true
    docker rmi -f "$pg_image" "$pg_build_image" "$mongo_image" > /dev/null 2>&1 || true
    if [ -n "$archive" ]; then rm -f "$archive"; fi
    rm -rf "$work"
}
trap cleanup EXIT INT TERM

echo "=== Packing punk archive for container builds ==="
archive_rel=$(sh "$root/tools/release/package.sh" "v0.0.0-ci-$run_id")
archive="$root/$archive_rel"
test -f "$archive" || { echo "container.sh: package.sh did not produce $archive" >&2; exit 1; }

docker network create "$net" > /dev/null

# ==============================================================================
# 1. Postgres container smoke test (`punk new server --db postgres`)
# ==============================================================================
echo "=== 1. Building Postgres container from punk new server --db postgres ==="
(
    cd "$work"
    "$punk" new server --db postgres pg-smoke
    cd pg-smoke
    cp "$root/test/fixtures/postgres-smoke/punk.toml" punk.toml
    cp "$root/test/fixtures/postgres-smoke/src/Main.punk" src/Main.punk
    "$punk" fmt src/Main.punk
    "$punk" check --schema src/Main.punk
    "$punk" check src/Main.punk
    stage_platforms_in_context "$root" "$PWD" postgres "$archive"
    docker build --build-arg PUNK_ARCHIVE=punk-ci.tar.gz -t "$pg_image" .
)

check_image "$pg_image" postgres

echo "=== Starting Postgres container and pg-smoke ==="
docker run -d --name "$pg_db" --network "$net" -p 127.0.0.1:0:5432 \
    -e POSTGRES_USER=smoke_owner \
    -e POSTGRES_PASSWORD=owner-secret \
    -e POSTGRES_DB=smoke \
    "$POSTGRES_IMAGE" > /dev/null
pg_ready=no
for _ in $(seq 60); do
    if docker exec "$pg_db" pg_isready -h 127.0.0.1 -U smoke_owner -d smoke > /dev/null 2>&1; then
        pg_ready=yes
        break
    fi
    if [ "$(docker inspect --format '{{.State.Running}}' "$pg_db" 2>/dev/null || echo false)" != true ]; then
        echo "container.sh: Postgres container exited early:" >&2
        docker logs "$pg_db" >&2 || true
        exit 1
    fi
    sleep 1
done
[ "$pg_ready" = yes ] || { echo "container.sh: Postgres did not become ready" >&2; docker logs "$pg_db" >&2 || true; exit 1; }
docker exec "$pg_db" psql -U smoke_owner -d smoke \
    -c "CREATE ROLE smoke_app LOGIN PASSWORD 'app-secret'" > /dev/null

# The image only needs `cargo build`. Rust links musl with GNU ld, which didn't find the app
# for the tests (#588). The build stage has all they need, and is still in Docker's cache.
echo "=== Running the server's own tests for musl ==="
docker build -q --target build --build-arg PUNK_ARCHIVE=punk-ci.tar.gz -t "$pg_build_image" "$work/pg-smoke" > /dev/null
docker run --rm --network "$net" \
    -e "PUNK_TEST_POSTGRES=postgres://smoke_owner:owner-secret@$pg_db/smoke?sslmode=disable" \
    "$pg_build_image" sh -euc '
        cd .punk/host
        cargo test --locked --target "$(uname -m)-unknown-linux-musl"
    '

docker run -d --name "$pg_app" --network "$net" -p 127.0.0.1:0:8080 \
    -e "DATABASE_OWNER_URL=postgres://smoke_owner:owner-secret@$pg_db/smoke?sslmode=disable" \
    -e "DATABASE_URL=postgres://smoke_app:app-secret@$pg_db/smoke?sslmode=disable" \
    "$pg_image" > /dev/null
pg_port=$(docker port "$pg_app" 8080/tcp | head -n 1 | awk -F: '{ print $NF }')
wait_for_http "$pg_app" "http://127.0.0.1:$pg_port/health" postgres
check_running_nonroot "$pg_app" postgres
run_http_smoke "http://127.0.0.1:$pg_port" postgres
docker rm -f "$pg_app" > /dev/null

echo "=== Requiring client certificates for the Postgres smoke database ==="
certs="$work/postgres-certs"
mkdir -p "$certs/app" "$certs/server"
# One trusted CA and an independent issuer for the negative case. All keys are
# throwaway. Only the server and client directories go into the containers.
for issuer in trusted other; do
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc \
        -days 2 -subj "/CN=$issuer smoke CA" \
        -keyout "$certs/$issuer.key" -out "$certs/$issuer.pem" 2>/dev/null
done
issue_cert() {
    prefix=$1
    issuer=$2
    common_name=$3
    extensions=$4
    printf '%s\n' "$extensions" > "$prefix.ext"
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc \
        -subj "/CN=$common_name" -keyout "$prefix.key" -out "$prefix.csr" 2>/dev/null
    openssl x509 -req -in "$prefix.csr" -CA "$certs/$issuer.pem" \
        -CAkey "$certs/$issuer.key" -CAcreateserial -days 2 -extfile "$prefix.ext" \
        -out "$prefix.pem" 2>/dev/null
    rm "$prefix.csr" "$prefix.ext"
}
issue_cert "$certs/server/server" trusted "$pg_db" "$(printf 'subjectAltName=DNS:%s,IP:127.0.0.1\nextendedKeyUsage=serverAuth' "$pg_db")"
issue_cert "$certs/app/client" trusted smoke-client "extendedKeyUsage=clientAuth"
issue_cert "$certs/app/wrong" other smoke-client "extendedKeyUsage=clientAuth"
cp "$certs/trusted.pem" "$certs/server/ca.pem"
cp "$certs/trusted.pem" "$certs/app/ca.pem"
# The generated image runs as a non-root UID. The mount contains only fixture material.
chmod 755 "$certs/app"
chmod 644 "$certs/app/"*.key

docker cp "$certs/server" "$pg_db:/tmp/smoke-tls"
docker exec -u 0 "$pg_db" sh -eu -c '
    mv /tmp/smoke-tls "$PGDATA/smoke-tls"
    chown -R postgres:postgres "$PGDATA/smoke-tls"
    chmod 600 "$PGDATA/smoke-tls/server.key"
    {
        echo "hostssl smoke all all cert map=smoke_client"
        echo "hostnossl smoke all all reject"
        cat "$PGDATA/pg_hba.conf"
    } > "$PGDATA/pg_hba.conf.new"
    mv "$PGDATA/pg_hba.conf.new" "$PGDATA/pg_hba.conf"
    printf "%s\n" "smoke_client smoke-client smoke_owner" "smoke_client smoke-client smoke_app" >> "$PGDATA/pg_ident.conf"
'
pg_sql() { docker exec "$pg_db" psql -v ON_ERROR_STOP=1 -U smoke_owner -d smoke "$@"; }
pg_sql -c "ALTER SYSTEM SET ssl_ca_file = 'smoke-tls/ca.pem'" \
    -c "ALTER SYSTEM SET ssl_cert_file = 'smoke-tls/server.pem'" \
    -c "ALTER SYSTEM SET ssl_key_file = 'smoke-tls/server.key'" \
    -c "ALTER SYSTEM SET ssl = on" -c "SELECT pg_reload_conf()" > /dev/null
for _ in $(seq 30); do
    [ "$(pg_sql -Atc 'SHOW ssl')" = on ] && break
    sleep 1
done
[ "$(pg_sql -Atc 'SHOW ssl')" = on ]
[ "$(pg_sql -Atc 'SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL')" = 0 ]

pg_mtls_port=$(docker port "$pg_db" 5432/tcp | head -n 1 | awk -F: '{ print $NF }')
(
    cd "$root/platforms/server/postgres"
    PUNK_TEST_POSTGRES_MTLS="127.0.0.1:$pg_mtls_port/smoke" \
        PUNK_TEST_POSTGRES_MTLS_CERTS="$certs/app" \
        cargo test --locked mutual_tls_authenticates_the_owner_and_the_app
)

app_url="postgres://smoke_app@$pg_db/smoke?sslmode=verify-full"
owner_url="postgres://smoke_owner@$pg_db/smoke?sslmode=verify-full"
DATABASE_CA=$(openssl base64 -A -in "$certs/trusted.pem")
DATABASE_CLIENT_CERT=$(openssl base64 -A -in "$certs/app/client.pem")
DATABASE_CLIENT_KEY=$(openssl base64 -A -in "$certs/app/client.key")
export DATABASE_CA DATABASE_CLIENT_CERT DATABASE_CLIENT_KEY
{
    sed '/^-----/d' "$certs/app/client.key" "$certs/app/wrong.key"
    printf '%s\n' "$DATABASE_CLIENT_KEY"
    openssl base64 -A -in "$certs/app/wrong.key"
    printf '\n'
} > "$certs/private-key-body"

check_mtls_logs() {
    docker logs "$pg_app" > "$certs/punk.log" 2>&1
    if grep -Fqf "$certs/private-key-body" "$certs/punk.log"; then
        echo "container.sh: Postgres client key appeared in the application log" >&2
        exit 1
    fi
}

run_mtls_smoke() {
    mtls_label=$1
    shift
    pg_sql -c 'TRUNCATE items' > /dev/null
    docker run -d --name "$pg_app" --network "$net" -p 127.0.0.1:0:8080 \
        "$@" "$pg_image" > /dev/null
    mtls_port=$(docker port "$pg_app" 8080/tcp | head -n 1 | awk -F: '{ print $NF }')
    wait_for_http "$pg_app" "http://127.0.0.1:$mtls_port/health" "$mtls_label"
    run_http_smoke "http://127.0.0.1:$mtls_port" "$mtls_label"
    check_mtls_logs
    docker rm -f "$pg_app" > /dev/null
}

file_options='sslrootcert=/certs/ca.pem&sslcert=/certs/client.pem&sslkey=/certs/client.key'
run_mtls_smoke "Postgres mTLS (PEM files)" \
    --mount "type=bind,source=$certs/app,target=/certs,readonly" \
    -e "DATABASE_OWNER_URL=$owner_url&$file_options" -e "DATABASE_URL=$app_url&$file_options"
run_mtls_smoke "Postgres mTLS (environment)" \
    -e DATABASE_CA -e DATABASE_CLIENT_CERT -e DATABASE_CLIENT_KEY \
    -e "DATABASE_OWNER_URL=$owner_url" -e "DATABASE_URL=$app_url"

reject_mtls() {
    expected=$1
    shift
    docker run -d --name "$pg_app" --network "$net" -e DATABASE_CA \
        -e "DATABASE_OWNER_URL=$owner_url" -e "DATABASE_URL=$app_url" \
        "$@" "$pg_image" > /dev/null
    code=$(timeout 30 docker wait "$pg_app")
    check_mtls_logs
    if [ "$code" != 1 ] || ! grep -Eiq "$expected" "$certs/punk.log"; then
        echo "container.sh: expected Postgres mTLS startup error matching $expected (exit $code)" >&2
        cat "$certs/punk.log" >&2
        exit 1
    fi
    docker rm -f "$pg_app" > /dev/null
}
reject_mtls "client certificate" # No client identity.
(
    DATABASE_CLIENT_CERT=$(openssl base64 -A -in "$certs/app/wrong.pem")
    DATABASE_CLIENT_KEY=$(openssl base64 -A -in "$certs/app/wrong.key")
    reject_mtls "unknown[ _]?ca|certificate|TLS handshake" -e DATABASE_CLIENT_CERT -e DATABASE_CLIENT_KEY
)
(
    app_url="$app_url&sslkey=/certs/client.key"
    reject_mtls "both sslkey and DATABASE_CLIENT_KEY" -e DATABASE_CLIENT_CERT -e DATABASE_CLIENT_KEY
)
unset DATABASE_CA DATABASE_CLIENT_CERT DATABASE_CLIENT_KEY
docker rm -f "$pg_db" > /dev/null

# ==============================================================================
# 2. MongoDB container smoke test (`punk new server --db mongo`)
# ==============================================================================
echo "=== 2. Building Mongo container from punk new server --db mongo ==="
(
    cd "$work"
    "$punk" new server --db mongo mongo-smoke
    cd mongo-smoke
    cat > punk.toml <<'EOF'
[app]
name = "mongo-smoke"
platform = "server"
main = "src/Main.punk"

[packages]
Json = "json"

[capabilities]
clock = true
random = true
log = true
kv = false
files = "none"

[capabilities.mongo]
collections = ["items"]
EOF
    cat > src/Main.punk <<'EOF'
module Main exposing (Settings, main)

import Json.Decode as D
import Json.Encode as E
import Json.Value
import Platform.Bson as Bson
import Platform.Config as Config
import Platform.Doc as Doc
import Platform.Filter as Filter
import Platform.Http as Http exposing [Request, Response]
import Platform.Log as Log
import Platform.Mongo as Mongo
import Platform.Uuid as Uuid


main =
    { settings = Config.succeed {}, handle! = handle! }


type alias Settings =
    {}


type alias Item =
    { id : Str
    , name : Str
    }


items : Mongo.Collection
items =
    Mongo.collection "items"
        |> Mongo.validate itemDecoder
        |> Mongo.index ["name"]


itemDecoder : Doc.Decoder Item
itemDecoder =
    Doc.map2 (fn id name = { id = id, name = name })
        (Doc.field "_id" Doc.text)
        (Doc.field "name" Doc.text)


itemDocument : Item -> Bson.Value
itemDocument item =
    Bson.object
        [ ("_id", Bson.text item.id)
        , ("name", Bson.text item.name)
        ]


type alias NewItem =
    { name : Str
    }


newItem : D.Decoder NewItem
newItem =
    D.map (fn name = { name = name })
        (D.field "name" D.string)


encodeItem : Item -> Value
encodeItem item =
    E.object
        [ ("id", E.string item.id)
        , ("name", E.string item.name)
        ]


type Route
    = Health
    | ListItems
    | CreateItem
    | ShowItem Str


toRoute : Request -> Maybe Route
toRoute req =
    case (Http.method req, Http.segments req) of
        (Get, ["health"]) ->
            Just Health

        (Get, ["items"]) ->
            Just ListItems

        (Post, ["items"]) ->
            Just CreateItem

        (Get, ["items", id]) ->
            Just (ShowItem id)

        _ ->
            Nothing


handle! : Settings -> Request => Response
handle! _ req =
    Log.info! "${req.method} ${req.path}"
    case route! req of
        Ok response ->
            response

        Err (MongoErr problem) ->
            Log.error! "storage failed (${problem.code}): ${problem.message}"
            problemJson 503 "storage unavailable"

        Err (DocErr problem) ->
            Log.error! "stored document failed: ${problem}"
            problemJson 500 "internal error"


route! : Request => Result Response _
route! req =
    case toRoute req of
        Just Health ->
            Ok (json 200 (E.object [("status", E.string "ok")]))

        Just ListItems ->
            found =
                try (items |> Mongo.find Filter.everything |> Mongo.all! itemDecoder)

            Ok (json 200 (E.list encodeItem found))

        Just CreateItem ->
            create! req.body

        Just (ShowItem id) ->
            found =
                try (items |> Mongo.find (Filter.equals "_id" (Bson.text id)) |> Mongo.first! itemDecoder)

            case found of
                Just item ->
                    Ok (json 200 (encodeItem item))

                Nothing ->
                    Ok (problemJson 404 "not found")

        Nothing ->
            Ok (problemJson 404 "not found")


create! : List U8 => Result Response _
create! body =
    case Str.fromUtf8 body of
        Err _ ->
            Ok (problemJson 400 "body must be UTF-8")

        Ok text ->
            case D.decodeString newItem text of
                Err problem ->
                    Ok (problemJson 400 (D.errorToString problem))

                Ok new ->
                    item =
                        { id = Uuid.toString (Uuid.generate! ())
                        , name = new.name
                        }

                    _ =
                        try (Mongo.insert! (itemDocument item) items)

                    Ok (json 201 (encodeItem item))


json : U16 -> Value -> Response
json status value =
    { status
    , headers = [("content-type", "application/json")]
    , body = Str.toUtf8 (E.encode 0 value)
    }


problemJson : U16 -> Str -> Response
problemJson status message =
    json status (E.object [("error", E.string message)])
EOF
    "$punk" fmt src/Main.punk
    "$punk" check --schema src/Main.punk
    "$punk" check src/Main.punk
    stage_platforms_in_context "$root" "$PWD" mongo "$archive"
    docker build --build-arg PUNK_ARCHIVE=punk-ci.tar.gz -t "$mongo_image" .
)

check_image "$mongo_image" mongo

echo "=== Starting Mongo container and mongo-smoke ==="
docker run -d --name "$mongo_db" --network "$net" \
    "$MONGO_IMAGE" --replSet rs0 --bind_ip_all > /dev/null
mongo_ready=no
for _ in $(seq 60); do
    if docker exec "$mongo_db" mongosh --quiet --eval 'db.runCommand({ping:1}).ok' > /dev/null 2>&1; then
        mongo_ready=yes
        break
    fi
    if [ "$(docker inspect --format '{{.State.Running}}' "$mongo_db" 2>/dev/null || echo false)" != true ]; then
        echo "container.sh: Mongo container exited early:" >&2
        docker logs "$mongo_db" >&2 || true
        exit 1
    fi
    sleep 1
done
[ "$mongo_ready" = yes ] || { echo "container.sh: Mongo did not become ready" >&2; docker logs "$mongo_db" >&2 || true; exit 1; }
docker exec "$mongo_db" mongosh --quiet --eval \
    "rs.initiate({_id: \"rs0\", members: [{_id: 0, host: \"$mongo_db:27017\"}]})" > /dev/null
mongo_primary=no
for _ in $(seq 60); do
    if [ "$(docker exec "$mongo_db" mongosh --quiet --eval 'db.hello().isWritablePrimary')" = true ]; then
        mongo_primary=yes
        break
    fi
    sleep 1
done
[ "$mongo_primary" = yes ] || { echo "container.sh: Mongo replica set did not become primary" >&2; docker logs "$mongo_db" >&2 || true; exit 1; }

docker run -d --name "$mongo_app" --network "$net" -p 127.0.0.1:0:8080 \
    -e "MONGO_URL=mongodb://$mongo_db:27017/?replicaSet=rs0&tls=false" \
    -e "MONGO_DATABASE=mongo_smoke" \
    "$mongo_image" > /dev/null
mongo_port=$(docker port "$mongo_app" 8080/tcp | head -n 1 | awk -F: '{ print $NF }')
wait_for_http "$mongo_app" "http://127.0.0.1:$mongo_port/health" mongo
check_running_nonroot "$mongo_app" mongo
run_http_smoke "http://127.0.0.1:$mongo_port" mongo
check_sigterm_drain "$mongo_app" "$mongo_port" mongo

echo "container.sh: Postgres and Mongo generated containers passed image, HTTP, and SIGTERM smoke checks"
