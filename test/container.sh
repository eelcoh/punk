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

# Pin Postgres and Mongo by multi-arch OCI index digest (same images as .github/workflows/punk.yml).
POSTGRES_IMAGE="postgres:16@sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a"
MONGO_IMAGE="mongo:7@sha256:9cd8fe3671ece58fce719a18daf16aab516a971f5f5ba59bed330ae10778c20f" # mongo:7 (7.0.50-jammy)

run_id="$$"
net="punk-container-$run_id"
pg_db="punk-pg-db-$run_id"
pg_app="punk-pg-app-$run_id"
pg_image="punk-ci-pg-smoke:$run_id"
mongo_db="punk-mongo-db-$run_id"
mongo_app="punk-mongo-app-$run_id"
mongo_image="punk-ci-mongo-smoke:$run_id"
work=$(mktemp -d)
archive=""

cleanup() {
    docker rm -f "$pg_app" "$pg_db" "$mongo_app" "$mongo_db" > /dev/null 2>&1 || true
    docker network rm "$net" > /dev/null 2>&1 || true
    docker rmi -f "$pg_image" "$mongo_image" > /dev/null 2>&1 || true
    if [ -n "$archive" ]; then rm -f "$archive"; fi
    rm -rf "$work"
}
trap cleanup EXIT INT TERM

echo "=== Packing punk archive for container builds ==="
archive_rel=$(sh "$root/tools/release/package.sh" "v0.0.0-ci-$run_id")
archive="$root/$archive_rel"
test -f "$archive" || { echo "container.sh: package.sh did not produce $archive" >&2; exit 1; }

docker network create "$net" > /dev/null

# Copies the repo's platform crates needed by an app into .punk/platforms/ and
# rewrites absolute repo paths in .punk/host/Cargo.toml to relative paths inside
# the Docker build context, without touching the generated Dockerfile.
stage_platforms_in_context() {
    app_dir=$1
    kind=$2
    dest="$app_dir/.punk/platforms"
    mkdir -p "$dest/server"
    cp -R "$root/platforms/roc-abi" "$dest/roc-abi"
    cp -R "$root/platforms/server/host" "$dest/server/host"
    if [ "$kind" = postgres ]; then
        cp -R "$root/platforms/server/postgres" "$dest/server/postgres"
        mkdir -p "$dest/server/hermit"
        cp -R "$root/platforms/server/hermit/vendor" "$dest/server/hermit/vendor"
    else
        cp -R "$root/platforms/server/mongo" "$dest/server/mongo"
    fi
    find "$dest" -type d -name target -prune -exec rm -rf {} +
    sed -i.bak "s|path = \"$root/platforms/|path = \"../platforms/|g" "$app_dir/.punk/host/Cargo.toml"
    rm -f "$app_dir/.punk/host/Cargo.toml.bak"
    cp "$archive" "$app_dir/punk-ci.tar.gz"
    (cd "$app_dir/.punk/host" && cargo generate-lockfile)
}

# Verifies image size, non-root metadata, and absence of any shell binary.
check_image() {
    image=$1
    label=$2

    size_bytes=$(docker image inspect --format '{{.Size}}' "$image")
    size_mib=$(awk -v b="$size_bytes" 'BEGIN { printf "%.2f", b / 1048576 }')
    echo "image size ($label): ${size_mib} MiB (${size_bytes} bytes)"
    [ "$size_bytes" -gt 0 ] || { echo "container.sh: $label image size is 0" >&2; exit 1; }

    img_user=$(docker image inspect --format '{{.Config.User}}' "$image")
    echo "image user ($label): ${img_user:-<empty>}"
    case "$img_user" in
        "" | 0 | 0:* | root | root:*)
            echo "container.sh: FAIL ($label): image is configured to run as root (${img_user:-<empty>})" >&2
            exit 1 ;;
    esac

    # Scan every file path in the image filesystem for shell binaries.
    probe="punk-probe-$run_id"
    docker create --name "$probe" "$image" > /dev/null
    shells=$(docker export "$probe" | tar -tf - | grep -E '(^|/)((ba|da|a|z|k)?sh|busybox)$' || true)
    docker rm -f "$probe" > /dev/null
    if [ -n "$shells" ]; then
        echo "container.sh: FAIL ($label): image contains shell binaries:" >&2
        printf '%s\n' "$shells" >&2
        exit 1
    fi

    # Confirm invoking /bin/sh or /bin/bash cannot succeed.
    for sh_bin in /bin/sh /bin/bash; do
        if docker run --rm --entrypoint "$sh_bin" "$image" -c "echo shell" > /dev/null 2>&1; then
            echo "container.sh: FAIL ($label): $sh_bin executed inside image" >&2
            exit 1
        fi
    done
    echo "ok   image ($label): non-root ($img_user), no shell, ${size_mib} MiB"
}

check_running_nonroot() {
    container=$1
    label=$2
    uids=$(docker top "$container" -o uid,user,pid,comm | awk 'NR > 1 { print $1 " " $2 }')
    if [ -z "$uids" ]; then
        echo "container.sh: FAIL ($label): no running process found in $container" >&2
        exit 1
    fi
    if printf '%s\n' "$uids" | awk '$1 == "0" || $2 == "root" { found = 1 } END { exit !found }'; then
        echo "container.sh: FAIL ($label): container process is running as root:" >&2
        docker top "$container" -o uid,user,pid,comm >&2
        exit 1
    fi
    echo "ok   runtime user ($label): non-root ($(printf '%s' "$uids" | tr '\n' ' '))"
}

wait_for_http() {
    container=$1
    url=$2
    label=$3
    for _ in $(seq 60); do
        if curl -fsS -m 2 "$url" > /dev/null 2>&1; then
            return 0
        fi
        running=$(docker inspect --format '{{.State.Running}}' "$container" 2>/dev/null || echo false)
        if [ "$running" != true ]; then
            echo "container.sh: $label container exited early:" >&2
            docker logs "$container" >&2 || true
            exit 1
        fi
        sleep 1
    done
    echo "container.sh: $label did not become healthy at $url:" >&2
    docker logs "$container" >&2 || true
    exit 1
}

run_http_smoke() {
    base=$1
    label=$2
    failures=0
    check() {
        if [ "$2" = "$3" ]; then
            echo "ok   $label: $1"
        else
            echo "FAIL $label: $1: expected '$2', got '$3'" >&2
            failures=$((failures + 1))
        fi
    }
    status() { curl -s -o /dev/null -w '%{http_code}' "$@" || true; }

    health=$(curl -fsS "$base/health")
    check "GET /health" '{"status":"ok"}' "$health"
    check "GET /items initially empty" '[]' "$(curl -fsS "$base/items")"

    created=$(curl -s -w '\n%{http_code}' -X POST "$base/items" -d '{"name":"first"}')
    create_code=$(printf '%s\n' "$created" | tail -n 1)
    create_body=$(printf '%s\n' "$created" | sed '$d')
    check "POST /items status" 201 "$create_code"
    id=$(printf '%s' "$create_body" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
    check "POST /items returns id" yes "$([ -n "$id" ] && echo yes || echo no)"

    show_body=$(curl -fsS "$base/items/$id")
    check "GET /items/<id> returns created item" 1 "$(printf '%s' "$show_body" | grep -c '"name":"first"' || true)"
    list_body=$(curl -fsS "$base/items")
    check "GET /items lists created item" 1 "$(printf '%s' "$list_body" | grep -c "\"$id\"" || true)"
    check "GET /unknown is 404" 404 "$(status "$base/unknown")"

    if [ "$failures" -gt 0 ]; then
        echo "container.sh: $label had $failures HTTP smoke test failure(s)" >&2
        exit 1
    fi
}

# ==============================================================================
# 1. Postgres container smoke test (`punk new server --db postgres`)
# ==============================================================================
echo "=== 1. Building Postgres container from punk new server --db postgres ==="
(
    cd "$work"
    "$punk" new server --db postgres pg-smoke
    cd pg-smoke
    cat > punk.toml <<'EOF'
[app]
name = "pg-smoke"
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

[capabilities.postgres]
items = ["read", "insert"]
EOF
    cat > src/Main.punk <<'EOF'
module Main exposing (Settings, main)

import Json.Decode as D
import Json.Encode as E
import Json.Value
import Platform.Config
import Platform.Db
import Platform.Http exposing [Request, Response]
import Platform.Log
import Platform.Uuid


main =
    { settings = Config.succeed {}, handle! = handle! }


type alias Settings =
    {}


type alias Item =
    { id : Uuid
    , name : Str
    }


table items : Item
    key id
    read everyone
    insert everyone
    update everyone
    delete everyone


allItems : Db.Query (List Item)
allItems =
    items
        |> Db.all


findItem : Uuid -> Db.Query (Maybe Item)
findItem id =
    items
        |> Db.filter (fn item = item.id == id)
        |> Db.first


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
        [ ("id", E.string (Uuid.toString item.id))
        , ("name", E.string item.name)
        ]


type Route
    = Health
    | ListItems
    | CreateItem
    | ShowItem Uuid


toRoute : Request -> Maybe Route
toRoute req =
    case (Http.method req, Http.segments req) of
        (Get, ["health"]) ->
            Just Health

        (Get, ["items"]) ->
            Just ListItems

        (Post, ["items"]) ->
            Just CreateItem

        (Get, ["items", raw]) ->
            Maybe.map ShowItem (Uuid.fromString raw)

        _ ->
            Nothing


handle! : Settings -> Request => Response
handle! _ req =
    Log.info! "${req.method} ${req.path}"
    case route! req of
        Ok response ->
            response

        Err (PgErr problem) ->
            Log.error! "storage failed (${problem.code}): ${problem.message}"
            problemJson 503 "storage unavailable"

        Err (RowErr problem) ->
            Log.error! "stored row failed: ${problem}"
            problemJson 500 "internal error"


route! : Request => Result Response _
route! req =
    case toRoute req of
        Just Health ->
            Ok (json 200 (E.object [("status", E.string "ok")]))

        Just ListItems ->
            found =
                try Db.run! allItems

            Ok (json 200 (E.list encodeItem found))

        Just CreateItem ->
            create! req.body

        Just (ShowItem id) ->
            found =
                try Db.run! (findItem id)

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
                        { id = Uuid.generate! ()
                        , name = new.name
                        }

                    _ =
                        try Db.run! (Db.insert item items)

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
    stage_platforms_in_context "$PWD" postgres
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
import Platform.Bson
import Platform.Config
import Platform.Doc
import Platform.Filter
import Platform.Http exposing [Request, Response]
import Platform.Log
import Platform.Mongo
import Platform.Uuid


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
    stage_platforms_in_context "$PWD" mongo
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

echo "container.sh: Postgres and Mongo generated containers passed image and HTTP smoke checks"
