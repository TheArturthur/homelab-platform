#!/usr/bin/env bash
# =============================================================================
# rollback-db-volume.sh
#
# Rolls the `db` service of the immich Compose stack BACK to the original state:
# bind mount at /srv/data/appdata/immich/db + compose.yaml with the
# ${DB_DATA_LOCATION} volume line.
#
# Prerequisites (produced by migrate-db-volume.sh):
#   - compose.yaml.original  (the original compose.yaml)
#   - <db_dir>.migrated-backup  (the bind source with the database, moved away)
#
# Optional fallback: if neither pre-requisite is present, the data is restored
# from the named volume itself (docker cp).
#
# What it does
#   0. Pre-flight: compose file + db service exist.
#   1. Stops the db service.
#   2. Restores compose.yaml from compose.yaml.original.
#   3. Restores the bind source data.
#   4. Starts the db service with the original bind mount.
#
# After a successful rollback the stack behaves exactly as it did before the
# migration.  The unused named volume 'immich_db' is left in place (docker does
# not remove named volumes automatically).
# =============================================================================
set -euo pipefail

STACK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="$STACK_DIR/compose.yaml"
ORIGINAL_FILE="$STACK_DIR/compose.yaml.original"
DB_DIR="/srv/data/appdata/immich/db"
DB_DIR_MIGRATED="$DB_DIR.migrated-backup"
VOLUME_NAME="immich_db"
# Compose resolves the top-level `volumes:` entry `immich_db` to
# "<project>_immich_db".  Use the same name the stack actually references.
project="$(sed -n 's/^name:[[:space:]]*//p' "$STACK_DIR/compose.yaml" | head -n 1)"
if [ -z "$project" ]; then
  fail "could not determine Compose project name from $STACK_DIR/compose.yaml"
fi
VOLUME_NAME="${project}_${VOLUME_NAME}"
log "named volume target: $VOLUME_NAME (project-prefixed compose name)"

log() { echo "[rollback-db] $*"; }
fail() { log "ERROR: $*"; exit 1; }

# ---------------------------------------------------------------------------
# 0. Pre-flight
# ---------------------------------------------------------------------------
command -v docker >/dev/null 2>&1 || fail "docker not found in PATH"

docker compose -f "$COMPOSE_FILE" ps --services | grep -qx 'db' \
  || fail "db service not found in $COMPOSE_FILE"

[ -f "$ORIGINAL_FILE" ] \
  || fail "missing required backup $ORIGINAL_FILE (run migrate-db-volume.sh first)"

# ---------------------------------------------------------------------------
# 1. Stop the db service
# ---------------------------------------------------------------------------
log "stopping db service"
docker compose -f "$COMPOSE_FILE" stop db \
  || fail "docker compose stop db failed"

# ---------------------------------------------------------------------------
# 2. Restore the original compose.yaml (bind mount config)
# ---------------------------------------------------------------------------
log "restoring compose.yaml from $ORIGINAL_FILE"
cp "$ORIGINAL_FILE" "$COMPOSE_FILE" \
  || fail "cannot restore compose.yaml"

# ---------------------------------------------------------------------------
# 3. Restore the bind source data
# ---------------------------------------------------------------------------
# Restore the bind source data.  The migration steps 1-3 move the database into
# <db_dir>.migrated-backup; if that directory is empty (e.g. a partial/rolled-
# back run), fall back to the named volume itself.
if [ -d "$DB_DIR_MIGRATED" ] && [ -n "$(ls -A "$DB_DIR_MIGRATED" 2>/dev/null)" ]; then
  log "restoring bind source from $DB_DIR_MIGRATED"
  mv "$DB_DIR" "$DB_DIR.migrated-backup.hold" 2>/dev/null || true
  mv "$DB_DIR_MIGRATED" "$DB_DIR" \
    || fail "cannot restore bind source from $DB_DIR_MIGRATED"
elif [ -d "$DB_DIR" ]; then
  log "bind source $DB_DIR already present - nothing to restore"
else
  # Edge case: migration data still lives in the named volume.
  log "bind source missing - restoring from named volume '$VOLUME_NAME' via docker cp"
  docker run --rm \
    -v "$VOLUME_NAME":/src:ro \
    -v "$DB_DIR":/dst \
    alpine sh -c 'cp -a /src/. /dst/' \
    || fail "cannot restore bind source from named volume"
fi

# ---------------------------------------------------------------------------
# 4. Start the db service with the original bind mount
# ---------------------------------------------------------------------------
log "starting db service (bind mount $DB_DIR)"
docker compose -f "$COMPOSE_FILE" up -d db \
  || fail "docker compose up -d db failed"

log "ROLLBACK COMPLETE: db service back on the original bind mount $DB_DIR"
