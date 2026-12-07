#!/usr/bin/env bash
# Moves a HelixSync database from Postgres 16 to Postgres 19.
#
# Run it once, from the folder with your compose file, after pulling the
# release that switched to Postgres 19 and before starting it:
#
#   git pull
#   ./scripts/upgrade-postgres-16-to-19.sh                 # docker-compose.prod.yml
#   ./scripts/upgrade-postgres-16-to-19.sh docker-compose.yml
#
# What it does:
#   1. stops the stack (volumes are kept);
#   2. starts Postgres 19 on its new volume (helixsync_pgdata);
#   3. starts the old Postgres 16 on the old volume (helixsync_postgres_data),
#      next to it, for the copy only;
#   4. copies the database with pg_dump | psql and checks that every table has
#      the same number of rows on both sides;
#   5. stops Postgres 16 and starts the whole stack on 19.
#
# The old volume is never modified or deleted: if anything goes wrong, check
# out the previous release and start it again. Once the new setup works,
# delete the old volume yourself (the command is printed at the end).
set -euo pipefail

COMPOSE_FILE=${1:-docker-compose.prod.yml}
OLD_IMAGE="postgres:16-alpine@sha256:aa6cb33cf4c19c765cefcf48d96176258800870a9a1e930ad126200f9d825139"

say() { printf '\n==> %s\n' "$*"; }
die() { printf '\nerror: %s\n' "$*" >&2; exit 1; }
dc() { docker compose -f "$COMPOSE_FILE" "$@"; }

[ -f "$COMPOSE_FILE" ] || die "$COMPOSE_FILE not found; run this from the folder that has it"
dc config --images | grep -q '^postgres:19' \
  || die "$COMPOSE_FILE does not use Postgres 19 yet; pull the new release first"

project=$(dc config | sed -n '1s/^name: *//p')
[ -n "$project" ] || die "could not read the compose project name"
old_volume="${project}_helixsync_postgres_data"
new_volume="${project}_helixsync_pgdata"
temp_container="${project}-pg16-upgrade"
# Written into the new volume once the copy is checked; the compose file's
# postgres-16-check service lets the stack start only when it is there.
MARKER=.moved-from-postgres-16

# Compose creates the old volume empty on a new install: nothing to move then.
old_major=""
if docker volume inspect "$old_volume" >/dev/null 2>&1; then
  old_major=$(docker run --rm -v "$old_volume:/old:ro" --entrypoint sh "$OLD_IMAGE" \
    -c 'cat /old/PG_VERSION 2>/dev/null || true')
fi
if [ -z "$old_major" ]; then
  say "No Postgres 16 data ($old_volume): nothing to move."
  exit 0
fi
[ "$old_major" = 16 ] || die "$old_volume holds Postgres $old_major, expected 16"

if docker volume inspect "$new_volume" >/dev/null 2>&1 \
  && docker run --rm -v "$new_volume:/new:ro" --entrypoint test "$OLD_IMAGE" -f "/new/$MARKER"; then
  say "Already moved to Postgres 19: nothing to do."
  exit 0
fi

cleanup() { docker rm -f "$temp_container" >/dev/null 2>&1 || true; }
trap cleanup EXIT

say "Stopping HelixSync (volumes are kept)"
dc down

say "Starting Postgres 19"
# --no-deps: postgres-16-check would refuse to start Postgres before the move.
dc up -d --wait --no-deps postgres
new_container=$(dc ps -q postgres)
network=$(docker inspect -f '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}}{{"\n"}}{{end}}' "$new_container" | head -n 1)

say "Starting Postgres 16 on $old_volume (read for the copy only)"
docker run -d --rm --name "$temp_container" --network "$network" \
  -v "$old_volume:/var/lib/postgresql/data" "$OLD_IMAGE" >/dev/null
for _ in $(seq 60); do
  docker exec "$temp_container" pg_isready -q -h localhost >/dev/null 2>&1 && break
  sleep 1
done
docker exec "$temp_container" pg_isready -q -h localhost || die "Postgres 16 did not start"

# Row count of every table, to compare both sides after the copy.
count_sql="
  SELECT table_name || ' ' || (xpath('/row/c/text()',
           query_to_xml(format('SELECT count(*) AS c FROM %I.%I', table_schema, table_name),
                        false, true, '')))[1]::text
  FROM information_schema.tables
  WHERE table_schema = 'public' AND table_type = 'BASE TABLE'
  ORDER BY table_name"

# Runs inside the Postgres 19 container, whose environment has the user,
# password and database from .env; the old cluster was created with the same.
in_new() { dc exec -T -e OLD_HOST="$temp_container" -e COUNT_SQL="$count_sql" postgres sh -ec "$1"; }

# A Postgres 19 database that already has accounts was moved before (or is
# in use): copying again would overwrite it with the old data.
users_on_new=0
has_users=$(in_new 'psql -At -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT to_regclass('"'"'public.users'"'"') IS NOT NULL"')
if [ "$has_users" = t ]; then
  users_on_new=$(in_new 'psql -At -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT count(*) FROM public.users"')
fi
if [ "$users_on_new" != 0 ]; then
  cleanup
  dc up -d
  die "Postgres 19 already has data ($users_on_new accounts): it was moved before, nothing was copied. HelixSync was started again."
fi

say "Copying the database"
in_new '
  set -o pipefail
  export PGPASSWORD="$POSTGRES_PASSWORD"
  pg_dump -h "$OLD_HOST" -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists \
    | psql -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" >/dev/null
'

say "Checking row counts"
old_counts=$(in_new 'PGPASSWORD="$POSTGRES_PASSWORD" psql -At -h "$OLD_HOST" -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "$COUNT_SQL"')
new_counts=$(in_new 'psql -At -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "$COUNT_SQL"')
if [ "$old_counts" != "$new_counts" ]; then
  diff <(echo "$old_counts") <(echo "$new_counts") >&2 || true
  die "row counts differ; HelixSync was not started. Postgres 16 data is untouched in $old_volume"
fi
echo "$new_counts" | sed 's/^/    /'

dc exec -T postgres touch "/var/lib/postgresql/$MARKER"

say "Stopping Postgres 16"
cleanup

say "Starting HelixSync on Postgres 19"
dc up -d

say "Done."
cat <<EOF
The old Postgres 16 data is still in the volume $old_volume.
Once HelixSync works, delete it with:

    docker compose -f $COMPOSE_FILE rm -f postgres-16-check
    docker volume rm $old_volume

(Compose then keeps an empty volume of that name; it is not used.)
EOF
