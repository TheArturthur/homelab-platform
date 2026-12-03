#!/usr/bin/env bash
# Is Ollama using the GPU? If not, fix it automatically.
#
# Background: Ollama once started with a stale GPU detection and silently ran on CPU for two
# days; a `docker restart ollama` fixed it. At startup Ollama logs one "inference compute"
# line per device: library=CUDA with a GPU, library=cpu without. Only the container's current
# start (since its StartedAt) is inspected.
#
# Self-heal: when on CPU, restart the container at most MAX_RESTARTS times per WINDOW_S
# seconds (so a genuinely missing GPU cannot cause a restart loop). If it is still on CPU
# afterwards the metric stays 0 and the "Ollama Without GPU" alert fires: a human has to look.
#
# Metrics (node_exporter textfile collector):
#   ollama_gpu_available 1|0            (no metric when the container is not running: other alerts cover that)
#   ollama_gpu_selfheal_restarts        restarts done by the probe in the current window
#   ollama_gpu_probe_last_run_timestamp_seconds
set -euo pipefail

CONTAINER="${OLLAMA_CONTAINER:-ollama}"
METRIC_FILE="${OLLAMA_GPU_METRIC_FILE:-/var/lib/node_exporter/textfile/ollama_gpu.prom}"
STATE_FILE="${OLLAMA_GPU_STATE_FILE:-/var/lib/ollama-gpu-probe/restarts}"  # one timestamp per restart
MAX_RESTARTS="${OLLAMA_GPU_MAX_RESTARTS:-2}"
WINDOW_S="${OLLAMA_GPU_WINDOW_S:-21600}"  # 6 h
DRY_RUN="${OLLAMA_GPU_DRY_RUN:-0}"         # 1: say what would happen, do not restart
TMP="${METRIC_FILE}.$$"
now="$(date +%s)"

started="$(docker inspect -f '{{if .State.Running}}{{.State.StartedAt}}{{end}}' "$CONTAINER" 2>/dev/null || true)"
if [[ -z "$started" ]]; then
  rm -f "$METRIC_FILE"
  exit 0
fi

lines="$(docker logs --since "$started" "$CONTAINER" 2>&1 | grep 'msg="inference compute"' || true)"
if [[ -z "$lines" ]]; then
  exit 0  # still starting: decided on the next pass
fi

gpu=0
if grep -q 'library=CUDA' <<<"$lines"; then
  gpu=1
fi

# Recent restarts (inside the window); old ones are forgotten.
mkdir -p "$(dirname "$STATE_FILE")"
recent=()
if [[ -f "$STATE_FILE" ]]; then
  while read -r ts; do
    [[ "$ts" =~ ^[0-9]+$ ]] && (( now - ts < WINDOW_S )) && recent+=("$ts")
  done <"$STATE_FILE"
fi

if (( gpu == 0 )) && (( ${#recent[@]} < MAX_RESTARTS )); then
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "DRY RUN: would restart $CONTAINER (restart $(( ${#recent[@]} + 1 ))/$MAX_RESTARTS)"
  else
    logger -t ollama-gpu-probe "Ollama on CPU: restart $(( ${#recent[@]} + 1 ))/$MAX_RESTARTS to recover the GPU"
    docker restart "$CONTAINER" >/dev/null
    recent+=("$now")
  fi
fi
printf '%s\n' "${recent[@]}" >"$STATE_FILE"

{
  echo "# HELP ollama_gpu_available 1 if Ollama detected the GPU at its current start, 0 if it runs on CPU only."
  echo "# TYPE ollama_gpu_available gauge"
  echo "ollama_gpu_available{container=\"$CONTAINER\"} $gpu"
  echo "# HELP ollama_gpu_selfheal_restarts Restarts done by the probe to recover the GPU in the last $(( WINDOW_S / 3600 )) h."
  echo "# TYPE ollama_gpu_selfheal_restarts gauge"
  echo "ollama_gpu_selfheal_restarts{container=\"$CONTAINER\"} ${#recent[@]}"
  echo "# HELP ollama_gpu_probe_last_run_timestamp_seconds Last probe run."
  echo "# TYPE ollama_gpu_probe_last_run_timestamp_seconds gauge"
  echo "ollama_gpu_probe_last_run_timestamp_seconds $now"
} >"$TMP"
mv "$TMP" "$METRIC_FILE"
