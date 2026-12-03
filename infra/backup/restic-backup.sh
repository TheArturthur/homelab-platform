#!/usr/bin/env bash
# Nightly backup: logical dumps of every database container, then restic to an offsite B2 repository.
#
# Flow
#   1. Find running MariaDB / MySQL / Postgres containers and dump each one.
#      A dump is only accepted when two consecutive dumps hash identically
#      (up to DUMP_ATTEMPTS tries) and the trailer marker is present.
#      MySQL/MariaDB tables are checked (mysqlcheck / mariadb-check) before dumping.
#   2. restic backup of the paths in /etc/restic/include.txt.
#   3. Verify the upload: sha256 of every fresh dump compared to `restic dump`,
#      plus a rotating sample of other files (byte-capped per night, per-file cap
#      VERIFY_MAX_FILE_BYTES so a huge file cannot trigger an expensive download).
#   4. restic forget (retention) only if the backup itself succeeded.
#   5. restic check --read-data-subset=n/t, rotating through the repo so the whole
#      repository is read back every CHECK_SUBSET_TOTAL nights.
#
# Alerting
#   - Hard failures are collected in FAILURES[] -> ntfy (high priority) + exit 1.
#   - Soft problems (frozen dump, oversized file, empty sample) are collected in
#     WARNINGS[] -> ntfy (low priority), exit 0, so systemd does not mark the unit
#     failed for something that is not a backup failure.
#   - A dump whose content is identical for STALE_DUMP_DAYS nights raises a
#     "possibly frozen dump" warning (source or credential stuck).
#
# Requires /var/lib/restic-verify-state (root:root, 0700) to exist before the first run.
set -euo pipefail

# Repository location and credentials (RESTIC_REPOSITORY, RESTIC_PASSWORD_FILE, B2 keys); kept outside git.
source /etc/restic/restic-b2.env

# Optional: NTFY_URL (e.g. https://ntfy.example.com), NTFY_TOPIC, NTFY_TOKEN
NOTIFY_ENV=/etc/restic/notify.env
[[ -r "$NOTIFY_ENV" ]] && source "$NOTIFY_ENV"

LOG_FILE="/var/log/restic-backup.log"
HOST_TAG="$(hostname -s)"
BACKUP_DIR="/mnt/backups/databases"
BACKUP_DATE="$(date +%F)"
DUMP_ATTEMPTS=4          # max dumps per DB while looking for two identical in a row
VERIFY_UPLOAD=1          # 1 = download from the snapshot and compare sha256
VERIFY_SAMPLE_FILES=40   # besides the dumps: files from the snapshot to spot-check
VERIFY_SAMPLE_BYTES=$((1024 * 1024 * 1024))  # byte cap for the sample download, per night
VERIFY_MAX_FILE_BYTES=$((8 * 1024 * 1024 * 1024))  # no single file larger than this is downloaded
LOCAL_KEEP_DAYS=""       # empty = keep local dumps; e.g. 14 to rotate

# --- state persisted between runs -----------------------------------
STATE_DIR="/var/lib/restic-verify-state"
SAMPLE_STATE_FILE="$STATE_DIR/sample-last-verified.tsv"   # b64path<TAB>epoch
DUMP_HASH_STATE_FILE="$STATE_DIR/dump-hash-history.tsv"   # container<TAB>hash<TAB>streak<TAB>date
CHECK_SUBSET_COUNTER_FILE="$STATE_DIR/check-subset.counter"
CHECK_SUBSET_TOTAL=20     # one subset read per night -> full coverage every 20 nights
STALE_DUMP_DAYS=5         # identical dumps for this many nights (not runs) -> "frozen" warn()

exec >>"$LOG_FILE" 2>&1

echo "=== $(date -Is) backup start ==="

db_services=(mariadb postgres mysql)
FAILURES=()
WARNINGS=()
DUMPS_OK=()

fail() {
        echo "ERROR: $*"
        FAILURES+=("$*")
}

warn() {
        echo "WARN: $*"
        WARNINGS+=("$*")
}

notify() {
        local title="$1" body="$2" prio="${3:-default}"
        [[ -n "${NTFY_URL:-}" && -n "${NTFY_TOPIC:-}" ]] || return 0
        local auth=()
        [[ -n "${NTFY_TOKEN:-}" ]] && auth=(-H "Authorization: Bearer ${NTFY_TOKEN}")
        curl -fsS -m 20 "${auth[@]}" \
                -H "Title: ${title}" -H "Priority: ${prio}" -H "Tags: floppy_disk" \
                -d "$body" "${NTFY_URL%/}/${NTFY_TOPIC}" >/dev/null ||
                echo "WARN: could not send ntfy"
}

get_db_env_variable() {
        local container="$1"
        shift
        local variable_name value
        for variable_name in "$@"; do
                value="$(
                        docker inspect \
                                --format '{{range .Config.Env}}{{println .}}{{end}}' \
                                "$container" |
                        sed -n "s/^${variable_name}=//p" |
                        head -n 1
                )"
                if [[ -n "$value" ]]; then
                        printf '%s' "$value"
                        return 0
                fi
        done
        return 1
}

get_db_env_variables() {
        local db_service="$1" container="$2"
        DB_USER="" DB_PASS="" DB_NAME=""

        case "$db_service" in
                mysql|mariadb)
                        DB_USER="$(get_db_env_variable "$container" MARIADB_USER MYSQL_USER || true)"
                        DB_PASS="$(get_db_env_variable "$container" MARIADB_PASSWORD MYSQL_PASSWORD || true)"
                        DB_NAME="$(get_db_env_variable "$container" MARIADB_DATABASE MYSQL_DATABASE || true)"
                        if [[ -z "$DB_USER" || -z "$DB_PASS" ]]; then
                                DB_USER="root"
                                DB_PASS="$(get_db_env_variable "$container" MARIADB_ROOT_PASSWORD MYSQL_ROOT_PASSWORD || true)"
                                DB_NAME=""
                        fi
                        ;;
                postgres)
                        DB_USER="$(get_db_env_variable "$container" POSTGRES_USER || true)"
                        DB_USER="${DB_USER:-postgres}"
                        DB_PASS="$(get_db_env_variable "$container" POSTGRES_PASSWORD || true)"
                        ;;
                *)
                        return 1
                        ;;
        esac
}

run_dump() {
        local db_service="$1" container="$2" out="$3"
        case "$db_service" in
                mysql|mariadb)
                        local bin=mysqldump target=(--all-databases)
                        [[ "$db_service" == mariadb ]] && bin=mariadb-dump
                        [[ -n "$DB_NAME" ]] && target=("$DB_NAME")
                        docker exec -e MYSQL_PWD="$DB_PASS" "$container" "$bin" \
                                --user="$DB_USER" \
                                --single-transaction --routines --triggers --events \
                                "${target[@]}" > "$out"
                        ;;
                postgres)
                        docker exec -e PGPASSWORD="$DB_PASS" "$container" \
                                pg_dumpall --username="$DB_USER" > "$out"
                        ;;
        esac
}

dump_hash() {
        grep -Ev '^\\(un)?restrict |^-- Dump completed on ' "$1" | sha256sum | cut -d' ' -f1
}

dump_is_complete() {
        local db_service="$1" file="$2"
        case "$db_service" in
                postgres)      grep -q -- '-- PostgreSQL database cluster dump complete' < <(tail -n 5 "$file") ;;
                mysql|mariadb) grep -q -- '-- Dump completed on' < <(tail -n 3 "$file") ;;
        esac
}

check_mysql_tables() {
        local db_service="$1" container="$2"
        local bin=mysqlcheck out
        [[ "$db_service" == mariadb ]] && bin=mariadb-check
        if ! out="$(docker exec -e MYSQL_PWD="$DB_PASS" "$container" "$bin" \
                --user="$DB_USER" --all-databases --check --extended --silent 2>&1)"; then
                fail "$container: $bin failed: $(echo "$out" | head -n 3 | tr '\n' ' ')"
                return 1
        fi
        if grep -qiE 'error|corrupt|warning' <<<"$out"; then
                fail "$container: $bin found problems: $(echo "$out" | head -n 3 | tr '\n' ' ')"
                return 1
        fi
        echo "Integrity check OK: '$container' ($bin)"
}

check_dump_staleness() {
        local container="$1" hash="$2"
        local prev_hash prev_streak prev_date streak line tmp
        mkdir -p "$STATE_DIR" 2>/dev/null || true
        touch "$DUMP_HASH_STATE_FILE" 2>/dev/null || true

        line="$(awk -F'\t' -v c="$container" '$1==c{print}' "$DUMP_HASH_STATE_FILE" 2>/dev/null | tail -n 1)"
        prev_hash="$(cut -f2 <<<"$line" 2>/dev/null)"
        prev_streak="$(cut -f3 <<<"$line" 2>/dev/null)"
        prev_date="$(cut -f4 <<<"$line" 2>/dev/null)"
        prev_streak="${prev_streak:-0}"

        if [[ "$prev_date" == "$BACKUP_DATE" ]]; then
                streak="$prev_streak"
        elif [[ -n "$prev_hash" && "$prev_hash" == "$hash" ]]; then
                streak=$((prev_streak + 1))
        else
                streak=1
        fi

        tmp="$(mktemp)"
        awk -F'\t' -v c="$container" '$1!=c' "$DUMP_HASH_STATE_FILE" > "$tmp" 2>/dev/null || true
        printf '%s\t%s\t%s\t%s\n' "$container" "$hash" "$streak" "$BACKUP_DATE" >> "$tmp"
        mv "$tmp" "$DUMP_HASH_STATE_FILE"

        if (( streak >= STALE_DUMP_DAYS )); then
                warn "$container: possibly frozen dump -- same content $streak nights in a row (not a corruption alert; check whether '$container' is legitimately static or the source/credential is stuck)"
        fi
}

dump_container() {
        local db_service="$1" container="$2"
        local dump_file="${BACKUP_DIR}/${container}-${db_service}-${BACKUP_DATE}.sql"
        local a="${dump_file}.tmp.a" b="${dump_file}.tmp.b"
        local ha hb i matched=0

        if ! get_db_env_variables "$db_service" "$container"; then
                fail "$container: unsupported type '$db_service'"; return 0
        fi
        if [[ -z "$DB_USER" || -z "$DB_PASS" ]]; then
                fail "$container: cannot find user/password"; return 0
        fi

        if [[ "$db_service" != postgres ]]; then
                check_mysql_tables "$db_service" "$container" || return 0
        fi

        echo "Dumping '$container' as '$db_service' into '$dump_file'"

        if ! run_dump "$db_service" "$container" "$a"; then
                fail "$container: dump failed"; rm -f "$a"; return 0
        fi
        if ! dump_is_complete "$db_service" "$a"; then
                fail "$container: incomplete dump (trailer marker missing)"; rm -f "$a"; return 0
        fi
        ha="$(dump_hash "$a")"

        for (( i = 2; i <= DUMP_ATTEMPTS; i++ )); do
                if ! run_dump "$db_service" "$container" "$b" || ! dump_is_complete "$db_service" "$b"; then
                        fail "$container: verification dump $i failed"; rm -f "$a" "$b"; return 0
                fi
                hb="$(dump_hash "$b")"
                if [[ "$ha" == "$hb" ]]; then
                        matched=1; break
                fi
                echo "WARN: '$container' dumps $((i-1)) y $i distintos, reintento"
                mv "$b" "$a"; ha="$hb"
        done
        rm -f "$b"

        if (( ! matched )); then
                fail "$container: no two consecutive dumps matched after $DUMP_ATTEMPTS attempts"
                rm -f "$a"; return 0
        fi

        mv "$a" "$dump_file"
        DUMPS_OK+=("$dump_file")
        check_dump_staleness "$container" "$ha"
        echo "Dump completed and verified: '$dump_file' ($(du -h "$dump_file" | cut -f1), $((i)) dumps)"
}

dump_all_db_service_containers() {
        local db_service="$1" container image

        while IFS= read -r container; do
                [[ -n "$container" ]] || continue
                image="$(docker inspect --format '{{.Config.Image}}' "$container")"

                case "$db_service" in
                        mysql)    [[ "$image" == *mysql* && "$image" != *mariadb* ]] || continue ;;
                        mariadb)  [[ "$image" == *mariadb* ]] || continue ;;
                        postgres) [[ "$image" == *postgres* || "$image" == *pgvector* ]] || continue ;;
                esac

                dump_container "$db_service" "$container"
        done < <(docker ps --format '{{.Names}}')
}

mkdir -p "$BACKUP_DIR"
mkdir -p "$STATE_DIR"

for db_service in "${db_services[@]}"; do
        dump_all_db_service_containers "$db_service"
done

# --- restic backup ---------------------------------------------------------
summary_file="$(mktemp)"
backup_rc=0
backup_start="$(date +%s)"
restic backup \
        --files-from /etc/restic/include.txt \
        --exclude-file /etc/restic/exclude.txt \
        --tag "$HOST_TAG" \
        --tag daily \
        --json > "$summary_file" || backup_rc=$?

grep -v '"message_type":"status"' "$summary_file" | tail -n 20
snapshot_id="$(grep '"message_type":"summary"' "$summary_file" | sed -n 's/.*"snapshot_id":"\([0-9a-f]*\)".*/\1/p' | tail -n 1)"
rm -f "$summary_file"

if (( backup_rc != 0 )); then
        fail "restic backup exited with code $backup_rc"
fi

# --- verify that what was uploaded matches what is on disk ------------------------
verify_sample() {
        (( VERIFY_SAMPLE_FILES > 0 )) || return 0
        mkdir -p "$STATE_DIR" 2>/dev/null || true
        touch "$SAMPLE_STATE_FILE" 2>/dev/null || true

        local size b64path path local_sha remote_sha mtime epoch
        local checked=0 skipped=0 bytes=0 candidates=0
        local tmp_state candidates_file ranked_file
        tmp_state="$(mktemp)"
        candidates_file="$(mktemp)"
        ranked_file="$(mktemp)"

        if ! restic ls --json "$snapshot_id" |
                jq -r 'select(.struct_type == "node" and .type == "file" and .size > 0)
                         | "\(.size)\t\(.path|@base64)"' > "$candidates_file"
        then
                fail "sample verification: 'restic ls'/'jq' failed listing snapshot $snapshot_id"
                rm -f "$tmp_state" "$candidates_file" "$ranked_file"
                return 0
        fi

        awk -F'\t' '
                FILENAME == ARGV[1] { last[$1] = $2; next }
                { epoch = ($2 in last) ? last[$2] : 0; print epoch "\t" $1 "\t" $2 }
        ' "$SAMPLE_STATE_FILE" "$candidates_file" > "$ranked_file"
        rm -f "$candidates_file"

        while IFS=$'\t' read -r epoch size b64path; do
                candidates=$((candidates + 1))
                (( checked < VERIFY_SAMPLE_FILES )) || continue

                # Size check (plain text in $size) comes before decoding the path:
                # avoids spawning a base64 subprocess per remaining candidate once
                # the byte budget is used up.
                if (( size > VERIFY_MAX_FILE_BYTES )); then
                        path="$(base64 -d <<<"$b64path" 2>/dev/null)" || path="(undecodable path)"
                        warn "sample verification: '$path' ($((size / 1024 / 1024 / 1024)) GiB) exceeds VERIFY_MAX_FILE_BYTES, not downloaded; review manually if needed"
                        continue
                fi
                if (( bytes + size > VERIFY_SAMPLE_BYTES )); then
                        (( bytes == 0 )) || continue
                fi

                path="$(base64 -d <<<"$b64path" 2>/dev/null)" || { skipped=$((skipped + 1)); continue; }
                [[ "$path" == "$BACKUP_DIR"/* ]] && continue

                if ! mtime="$(stat -c %Y -- "$path" 2>/dev/null)" || (( mtime >= backup_start )); then
                        skipped=$((skipped + 1)); continue
                fi
                if ! local_sha="$(sha256sum -- "$path" | cut -d' ' -f1)"; then
                        skipped=$((skipped + 1)); continue
                fi
                remote_sha="$(restic dump "$snapshot_id" "$path" | sha256sum | cut -d' ' -f1)" || remote_sha="error"

                if [[ "$local_sha" != "$remote_sha" ]]; then
                        mtime="$(stat -c %Y -- "$path" 2>/dev/null || echo "$backup_start")"
                        if (( mtime >= backup_start )); then
                                skipped=$((skipped + 1)); continue
                        fi
                        fail "$path: snapshot $snapshot_id does not match disk (sample)"
                        checked=$((checked + 1)); bytes=$((bytes + size))
                        continue
                fi

                checked=$((checked + 1)); bytes=$((bytes + size))
                printf '%s\t%s\n' "$b64path" "$(date +%s)" >> "$tmp_state"
        done < <(sort -t "$(printf '\t')" -k1,1n "$ranked_file")
        rm -f "$ranked_file"

        cat "$SAMPLE_STATE_FILE" >> "$tmp_state" 2>/dev/null || true
        awk -F'\t' '!seen[$1]++' "$tmp_state" > "${tmp_state}.dedup"
        : > "$SAMPLE_STATE_FILE"
        while IFS=$'\t' read -r b64path epoch; do
                path="$(base64 -d <<<"$b64path" 2>/dev/null)" || continue
                [[ -e "$path" ]] && printf '%s\t%s\n' "$b64path" "$epoch" >> "$SAMPLE_STATE_FILE"
        done < "${tmp_state}.dedup"
        rm -f "$tmp_state" "${tmp_state}.dedup"

        echo "Sample verified: $checked files, $((bytes / 1024 / 1024)) MiB, $skipped skipped (changed or unreadable), $candidates candidates in the snapshot"

        if (( candidates == 0 )); then
                warn "sample verification: include.txt yielded no candidate files (check configuration; not a corruption alert)"
        elif (( checked == 0 )); then
                warn "sample verification: no file checked tonight (probably every candidate changed during the backup; not a corruption alert)"
        fi
}

if [[ "$VERIFY_UPLOAD" == 1 ]]; then
        if [[ -z "$snapshot_id" ]]; then
                fail "no snapshot_id: cannot verify the upload"
        else
                for f in "${DUMPS_OK[@]}"; do
                        local_sha="$(sha256sum "$f" | cut -d' ' -f1)"
                        remote_sha="$(restic dump "$snapshot_id" "$f" | sha256sum | cut -d' ' -f1)" || remote_sha="error"
                        if [[ "$local_sha" == "$remote_sha" ]]; then
                                echo "Upload verified: '$f'"
                        else
                                fail "$f: snapshot $snapshot_id does not match disk"
                        fi
                done
                verify_sample
        fi
fi

# Retention pause: while this file exists no snapshot is forgotten (e.g. while hardware is
# under suspicion and older snapshots must not age out of the retention window).
# Create: sudo touch /etc/restic-backup.no-forget   Remove it when the host is trusted again.
NO_FORGET_FILE=/etc/restic-backup.no-forget
if [[ -e "$NO_FORGET_FILE" ]]; then
        warn "restic forget paused: $NO_FORGET_FILE exists; no snapshot is forgotten until it is removed"
elif (( backup_rc == 0 )); then
        restic forget \
                --tag "$HOST_TAG" \
                --group-by host,tags \
                --keep-daily 7 \
                --keep-weekly 4 \
                --keep-monthly 6 \
                --keep-yearly 1 || fail "restic forget failed"
else
        echo "restic forget skipped: restic backup exited with code $backup_rc"
fi

mkdir -p "$STATE_DIR"
check_subset_n="$(cat "$CHECK_SUBSET_COUNTER_FILE" 2>/dev/null || echo 0)"
[[ "$check_subset_n" =~ ^[0-9]+$ ]] || check_subset_n=0
check_subset_n=$(( (check_subset_n % CHECK_SUBSET_TOTAL) + 1 ))
restic check --read-data-subset="${check_subset_n}/${CHECK_SUBSET_TOTAL}" || fail "restic check found errors (subset ${check_subset_n}/${CHECK_SUBSET_TOTAL})"
echo "$check_subset_n" > "$CHECK_SUBSET_COUNTER_FILE"

if [[ -n "$LOCAL_KEEP_DAYS" ]]; then
        find "$BACKUP_DIR" -maxdepth 1 -name '*.sql' -mtime +"$LOCAL_KEEP_DAYS" -delete
fi

if (( ${#FAILURES[@]} )); then
        printf -v body '%s\n' "${FAILURES[@]}"
        echo "=== $(date -Is) backup end with ${#FAILURES[@]} error(s) ==="
        notify "Restic backup finished with errors" "$body" high
        exit 1
fi

# Warnings (frozen dump, oversized file, empty sample) would otherwise only reach the log.
# With no fail() but some warn(), send a low-priority ntfy: informational, no exit 1.
if (( ${#WARNINGS[@]} )); then
        printf -v warn_body '%s\n' "${WARNINGS[@]}"
        notify "Restic backup finished with warnings" "$warn_body" low
fi

echo "=== $(date -Is) backup end OK (${#DUMPS_OK[@]} dumps, snapshot $snapshot_id, ${#WARNINGS[@]} warning(s)) ==="


