#!/usr/bin/env bash
# Daily dump of the Paperless database (Postgres container ppl-db) into a folder that the
# offsite sync job copies. It lives outside Paperless' MEDIA_ROOT so it does not create
# "orphaned file" warnings.
set -euo pipefail
DEST=/mnt/nas/backups/paperless
KEEP_DAYS=14
mkdir -p "$DEST"
out="$DEST/paperless-db-$(date +%Y%m%dT%H%M%S)-pg15.sql.gz"
tmp="$out.partial"
docker exec ppl-db pg_dump -U paperless -d paperless --clean --if-exists | gzip -9 > "$tmp"
gzip -t "$tmp"
zcat "$tmp" | tail -n 5 | grep -q "PostgreSQL database dump complete"
mv "$tmp" "$out"
find "$DEST" -name 'paperless-db-*.sql.gz' -mtime +"$KEEP_DAYS" -delete
echo "$(date -Is) OK $out $(du -h "$out" | cut -f1)"
