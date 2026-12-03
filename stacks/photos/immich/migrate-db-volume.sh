#!/usr/bin/env bash
# =============================================================================
# migrate-db-volume.sh
#
# Migrates the `db` service of the immich Compose stack from a HOST BIND MOUNT
# (/srv/data/appdata/immich/db) to the NAMED DOCKER VOLUME `immich_db` declared
# in compose.yaml.
#
# What it does
#   0. Pre-flight: db service exists, named volume created if needed.
#   1. Stops the db container (data stays consistent, container untouched).
#   2. Verifies the bind source still holds the database.
#   3. Copies the whole PGDATA directory into the named volume (ownership
#      preserved, matches what the container's initdb would have produced).
#   4. Verifies the two datasets are byte-for-byte identical (file list +
#      md5 checksums on both sides).
#   5. Removes the bind source (the "move" part of the migration).
#   6. Updates compose.yaml so the db service mounts the named volume.
#   7. Starts the db service.
#
# The original bind source is MOVED to <db_dir>.migrated-backup so that a full
# rollback is possible (see rollback-db-volume.sh).  compose.yaml is backed up
# to compose.yaml.original, which rollback-db-volume.sh restores.
#
# Exit status 0 = success, 1 = failure (state left as described in the logs).
# =============================================================================
set -euo pipefail

STACK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="$STACK_DIR/compose.yaml"
DB_DIR="/srv/data/appdata/immich/db"
VOLUME_NAME="immich_db"
COMPOSE_ORIGINAL="$STACK_DIR/compose.yaml.original"

log() { echo "[migrate-db] $*"; }
fail() { log "ERROR: $*"; exit 1; }

# ---------------------------------------------------------------------------
# 0. Pre-flight
# ---------------------------------------------------------------------------
command -v docker >/dev/null 2>&1 || fail "docker not found in PATH"
command -v python3 >/dev/null 2>&1 || fail "python3 not found in PATH"

# Compose resolves the top-level `volumes:` entry `immich_db` to a host volume
# name of "<project>_immich_db" (project name = `name:` field in the Compose
# file, here "immich").  Target the volume Docker actually uses.
project="$(sed -n 's/^name:[[:space:]]*//p' "$COMPOSE_FILE" | head -n 1)"
if [ -z "$project" ]; then
  fail "could not determine Compose project name from $COMPOSE_FILE (missing 'name:' field)"
fi
log "named volume target: ${project}_${VOLUME_NAME} (project-prefixed compose name)"
VOLUME_NAME="${project}_${VOLUME_NAME}"
log "named volume target: $VOLUME_NAME (project-prefixed compose name)"

docker compose -f "$COMPOSE_FILE" ps --services | grep -qx 'db' \
  || fail "db service not found in $COMPOSE_FILE"

if ! docker volume inspect "$VOLUME_NAME" >/dev/null 2>&1; then
  log "named volume '$VOLUME_NAME' does not exist yet - creating it"
  docker volume create "$VOLUME_NAME" \
    || fail "cannot create named volume '$VOLUME_NAME'"
fi

# ---------------------------------------------------------------------------
# 1. Stop the db service (data is consistent once postgres is shut down)
# ---------------------------------------------------------------------------
log "stopping db service"
docker compose -f "$COMPOSE_FILE" stop db \
  || fail "docker compose stop db failed"

# ---------------------------------------------------------------------------
# 2. Verify the bind source still holds the database
# ---------------------------------------------------------------------------
[ -d "$DB_DIR" ] || fail "bind source directory $DB_DIR is missing"
nfiles="$(docker run --rm -v "$DB_DIR":/d:ro alpine find /d -type f 2>/dev/null | wc -l)"
if [ "${nfiles}" -eq 0 ]; then
  fail "bind source $DB_DIR appears to be empty"
fi
log "bind source $DB_DIR contains $nfiles files - ready to migrate"

# ---------------------------------------------------------------------------
# 3. Replace the image-default database data in the named volume with the
#    bind source's content (the PGDATA the container has been serving via the
#    bind mount).  The volume is first cleared, then the bind source is copied
#    in with ownership/attributes preserved, so afterwards both sides carry the
#    exact same file list and checksums.
# ---------------------------------------------------------------------------
log "migrating data: bind source -> named volume (replacing image default)"
docker run --rm \
  -v "$DB_DIR":/src:ro \
  -v "$VOLUME_NAME":/vol:rw \
  alpine sh -c '
    # clear the image-default database out of the volume
    rm -rf /vol/* /vol/.[!.]* 2>/dev/null || true
    # copy the bind source PGDATA into the volume
    cp -a /src/. /vol/
  ' \
  || fail "cannot populate named volume from bind source"

# ---------------------------------------------------------------------------
# 4. Verify both sides are identical (file list + checksums)
# ---------------------------------------------------------------------------
log "verifying copy integrity"
cmp_out="$(
  docker run --rm \
    -v "$DB_DIR":/src:ro \
    -v "$VOLUME_NAME":/vol \
    alpine sh -c '
      cd /src && find . -type f -print0 | sort -z | xargs -0 md5sum > /tmp/src.md5
      cd /vol && find . -type f -print0 | sort -z | xargs -0 md5sum > /tmp/vol.md5
      diff -q /tmp/src.md5 /tmp/vol.md5
    '
)"
if [ -n "$cmp_out" ]; then
  fail "DATA MISMATCH between bind source and named volume: $cmp_out"
fi
nvol="$(docker run --rm -v "$VOLUME_NAME":/v alpine find /v -type f 2>/dev/null | wc -l)"
log "verification OK: $nvol files in named volume (bind source had $nfiles)"

# ---------------------------------------------------------------------------
# 5. Remove the bind source (the "move" part of the migration)
# ---------------------------------------------------------------------------
log "removing bind source $DB_DIR"
if [ -e "$DB_DIR.migrated-backup" ]; then
  log "removing previous migration backup $DB_DIR.migrated-backup"
  rm -rf "$DB_DIR.migrated-backup"
fi
mv "$DB_DIR" "$DB_DIR.migrated-backup" \
  || fail "cannot move bind source away (data is safe in $VOLUME_NAME)"

# ---------------------------------------------------------------------------
# 6. Point the db service at the named volume
# ---------------------------------------------------------------------------
log "pointing the db service at the named volume '$VOLUME_NAME'"
if grep -q 'DB_DATA_LOCATION' "$COMPOSE_FILE"; then
  log "compose.yaml still uses the bind mount - updating it"
  cp "$COMPOSE_FILE" "$COMPOSE_ORIGINAL" \
    || fail "cannot back up compose.yaml to $COMPOSE_ORIGINAL"

python3 - "$COMPOSE_FILE" <<'PY'
import sys

def fail(msg):
    sys.stderr.write("compose.yaml update error: %s\n" % msg)
    sys.exit(1)

path = sys.argv[1]
src = open(path).read()

old = """    volumes:
      #- immich_db:/var/lib/postgresql/data
      - ${DB_DATA_LOCATION}:/var/lib/postgresql/data
"""
new = """    volumes:
      - immich_db:/var/lib/postgresql/data
"""

if old in src:
    src = src.replace(old, new)
else:
    old2 = """    volumes:
      - ${DB_DATA_LOCATION}:/var/lib/postgresql/data
"""
    new2 = """    volumes:
      - immich_db:/var/lib/postgresql/data
"""
    if old2 in src:
        src = src.replace(old2, new2)
    else:
        fail("compose.yaml db service volume block does not match the expected "
             "bind-mount form (looked for the DB_DATA_LOCATION line)")

open(path, "w").write(src)
PY
  [ $? -eq 0 ] || fail "updating compose.yaml failed"
else
  log "compose.yaml already uses the named volume - nothing to edit"
fi
log "compose.yaml now mounts the named volume '$VOLUME_NAME'"

# ---------------------------------------------------------------------------
# 7. Start the db service
# ---------------------------------------------------------------------------
log "starting db service"
docker compose -f "$COMPOSE_FILE" up -d db \
  || fail "docker compose up -d db failed"

log "MIGRATION COMPLETE: db service now uses named volume '$VOLUME_NAME'"
