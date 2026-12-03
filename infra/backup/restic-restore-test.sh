#!/usr/bin/env bash
# Monthly restore test from the offsite restic repository.
#
# The nightly backup already compares a sample with `restic dump`. This job proves the
# whole restore path: `restic restore --verify` of the most recent dump of every database
# plus /etc into a temporary directory, then checks that each restored dump is complete
# (it carries its end-of-dump marker).
#
# Read-only against the repository: it never writes to it or to the original paths.
# Success -> Prometheus metrics in the node_exporter textfile collector.
# Failure -> ntfy + exit 1, no success metric, and the "Restore Test Stale" alert fires
# after 35 days without a success.
set -euo pipefail

# Same repository as restic-backup.sh.
source /etc/restic/restic-b2.env

NOTIFY_ENV=/etc/restic/notify.env
[[ -r "$NOTIFY_ENV" ]] && source "$NOTIFY_ENV"

LOG_FILE="/var/log/restic-restore-test.log"
BACKUP_DIR="/mnt/backups/databases"
EXTRA_PATHS=(/etc)
WORK_PARENT="/var/tmp"
METRIC_FILE="/var/lib/node_exporter/textfile/restic_restore_test.prom"

exec >>"$LOG_FILE" 2>&1
echo "=== $(date -Is) restore test start ==="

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

WORK=""
cleanup() { [[ -n "$WORK" && -d "$WORK" ]] && rm -rf -- "$WORK"; }
trap cleanup EXIT

die() {
	echo "ERROR: $*"
	notify "Restore test FAILED ($(hostname -s))" "$*" high
	exit 1
}

start=$(date +%s)

snapshot_id="$(restic snapshots latest --json | jq -r '.[0].short_id // empty')" ||
	die "could not read the latest snapshot"
[[ -n "$snapshot_id" ]] || die "the repository has no snapshots"
echo "Snapshot: $snapshot_id"

# Newest dump of each database: file name <container>-<engine>-YYYY-MM-DD.sql.
# Sort by date descending and keep the first per prefix -> "date<TAB>path".
mapfile -t latest < <(
	restic ls --json "$snapshot_id" "$BACKUP_DIR" |
		jq -r 'select(.struct_type == "node" and .type == "file" and (.path | endswith(".sql"))) | .path' |
		awk '{ f = $0; sub(/.*\//, "", f);
		       if (match(f, /-[0-9]{4}-[0-9]{2}-[0-9]{2}\.sql$/)) {
		         print substr(f, RSTART + 1, 10) "\t" substr(f, 1, RSTART - 1) "\t" $0 } }' |
		sort -t $'\t' -k1,1r | awk -F'\t' '!seen[$2]++ { print $1 "\t" $3 }'
)
(( ${#latest[@]} > 0 )) || die "snapshot $snapshot_id contains no dumps in $BACKUP_DIR"

# Live databases only: their latest dump is from the last week. A retired database
# leaves its last dump in the snapshot forever; it is logged, not restored.
newest="${latest[0]%%$'\t'*}"
cutoff="$(date -d "$newest -7 days" +%F)"
dumps=()
for row in "${latest[@]}"; do
	d="${row%%$'\t'*}" p="${row#*$'\t'}"
	if [[ "$d" > "$cutoff" || "$d" == "$cutoff" ]]; then dumps+=("$p")
	else echo "SKIP (database has no dumps since $d): $p"; fi
done
echo "Dumps to restore: ${#dumps[@]} (since $cutoff)"

WORK="$(mktemp -d "$WORK_PARENT/restic-restore-test.XXXXXX")"
includes=()
for p in "${dumps[@]}" "${EXTRA_PATHS[@]}"; do includes+=(--include "$p"); done

restic restore "$snapshot_id" --target "$WORK" --verify "${includes[@]}" ||
	die "restic restore --verify failed for snapshot $snapshot_id"

bad=()
bytes=0
for p in "${dumps[@]}"; do
	f="$WORK$p"
	if [[ ! -s "$f" ]]; then bad+=("$p: not restored or empty"); continue; fi
	bytes=$((bytes + $(stat -c %s -- "$f")))
	case "$p" in
	*-postgres-*) marker='database dump complete' ;;
	*) marker='Dump completed' ;;
	esac
	tail -c 4096 -- "$f" | grep -q "$marker" || bad+=("$p: missing end marker '$marker'")
done
[[ -s "$WORK/etc/hostname" ]] || bad+=("/etc/hostname not restored")

if (( ${#bad[@]} > 0 )); then
	printf 'BAD: %s\n' "${bad[@]}"
	die "$(printf '%s\n' "${bad[@]}" | head -10)"
fi

duration=$(( $(date +%s) - start ))
tmp="$METRIC_FILE.tmp"
cat >"$tmp" <<EOF
# HELP restic_restore_test_last_success_timestamp_seconds Last successful monthly restic restore test
# TYPE restic_restore_test_last_success_timestamp_seconds gauge
restic_restore_test_last_success_timestamp_seconds $(date +%s)
# HELP restic_restore_test_duration_seconds Duration of the last successful restore test
# TYPE restic_restore_test_duration_seconds gauge
restic_restore_test_duration_seconds $duration
# HELP restic_restore_test_restored_bytes Bytes of database dumps restored in the last successful test
# TYPE restic_restore_test_restored_bytes gauge
restic_restore_test_restored_bytes $bytes
EOF
mv "$tmp" "$METRIC_FILE"

echo "OK: ${#dumps[@]} dumps ($((bytes / 1024 / 1024)) MiB) + /etc restored and verified in ${duration}s"
echo "=== $(date -Is) restore test end ==="
