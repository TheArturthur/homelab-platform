#!/usr/bin/env bash
# Stack secrets with sops + age.
#   secrets.sh decrypt [stack_dir...]   regenerate every .env from its .env.sops
#   secrets.sh encrypt <file.env>       (re-)encrypt a .env after editing it
#   secrets.sh check                    list .env files with no .env.sops, or out of sync
# The age key lives in ~/.config/sops/age/keys.txt (a copy is kept in the password manager).
set -euo pipefail
cd /srv
is_blob() { head -c1 "$1" | grep -q "{"; }   # multi-line .env stored as a binary-mode sops file
dec() { local s="$1" out="${1%.sops}"; umask 077
  if is_blob "$s"; then sops -d --input-type json --output-type binary "$s" > "$out.tmp"
  else sops -d --input-type dotenv --output-type dotenv "$s" > "$out.tmp"; fi
  mv "$out.tmp" "$out"; echo "decrypted $out"; }
enc() { local f="$1"
  if sops -e --input-type dotenv --output-type dotenv --filename-override "$f.sops" "$f" > "$f.sops.tmp" 2>/dev/null; then :
  else sops -e --input-type binary --output-type json --filename-override "$f.sops" "$f" > "$f.sops.tmp"; fi
  mv "$f.sops.tmp" "$f.sops"; echo "encrypted $f.sops"; }
case "${1:-}" in
  decrypt) shift; if [ $# -eq 0 ]; then set -- stacks data/secrets; fi
           find "$@" -name "*.env.sops" -print0 | while IFS= read -r -d "" s; do dec "$s"; done ;;
  encrypt) shift; for f in "$@"; do enc "$f"; done ;;
  check)   find stacks data/secrets -name "*.env" | while read -r f; do
             [ -f "$f.sops" ] || { echo "UNENCRYPTED $f"; continue; }
             if [ "$f" -nt "$f.sops" ]; then echo "MODIFIED $f (re-encrypt it)"; fi; done; echo "check ok" ;;
  *) sed -n "2,6p" "$0"; exit 1 ;;
esac
