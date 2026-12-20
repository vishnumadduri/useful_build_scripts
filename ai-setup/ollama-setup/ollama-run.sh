#!/usr/bin/env bash
# Run a model on a chosen GPU, without switching the main Ollama service.
set -Eeuo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$HERE/lib/common.sh"

usage() {
  cat <<USAGE
Usage: ./ollama-run.sh <amd|nvidia> <model> [ollama run arguments...]

Runs a model on the chosen GPU. If the main Ollama service is already dedicated
to that GPU it is used directly; otherwise a temporary second server that only
sees that GPU is started, and stopped again when the last run using it ends.
The main service is never changed or restarted. No root needed.

Examples:
  ./ollama-run.sh nvidia qwen3:1.7b
  ./ollama-run.sh amd gpt-oss "Explain KV caches" --verbose

Environment:
  OLLAMA_CONTEXT_LENGTH   context size for the temporary server (default: Ollama's own)
  OLLAMA_NVIDIA_PORT      port of the temporary NVIDIA server (default 11435)
  OLLAMA_AMD_PORT         port of the temporary AMD server (default 11436)
Settings in config/<amd|nvidia>.env are applied to the temporary server too.
USAGE
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  amd)    GPU=amd;    WANT_LIB=ROCm; PORT="${OLLAMA_AMD_PORT:-11436}" ;;
  nvidia) GPU=nvidia; WANT_LIB=CUDA; PORT="${OLLAMA_NVIDIA_PORT:-11435}" ;;
  *) err "First argument must be 'amd' or 'nvidia'."; usage >&2; exit 2 ;;
esac
shift
[[ -n ${1:-} && $1 != -* ]] || { err "Model name missing."; usage >&2; exit 2; }
MODEL="$1"

[[ $EUID -ne 0 ]] || die "Run this as your normal user, not with sudo."
need_cmd ollama curl flock setsid
api_ready || die "The main Ollama service is not reachable at $OLLAMA_API. Start it: sudo systemctl start $SERVICE_NAME"

# The main service owns the model store, so downloads go through it.
if ! OLLAMA_HOST="$OLLAMA_API" ollama show "$MODEL" >/dev/null 2>&1; then
  info "Model '$MODEL' is not installed; downloading it through the main service..."
  OLLAMA_HOST="$OLLAMA_API" ollama pull "$MODEL" || die "Could not download '$MODEL'."
fi

if [[ $(current_backend) == "$GPU" ]]; then
  info "The main Ollama service already runs on $GPU only; using it."
  OLLAMA_HOST="$OLLAMA_API" exec ollama run "$@"
fi

# ------------------------------------------------------ temporary server ----
if [[ $GPU == amd ]]; then validate_amd || exit 1; else validate_nvidia || exit 1; fi
MODELS="$(effective_models_dir)"
[[ -r $MODELS/manifests && -x $MODELS/manifests && -r $MODELS/blobs && -x $MODELS/blobs ]] ||
  die "Your user cannot read the model store $MODELS."

RUN_DIR="${XDG_RUNTIME_DIR:-$HOME/.cache}/ollama-setup"
mkdir -p "$RUN_DIR"; chmod 700 "$RUN_DIR"
PID_FILE="$RUN_DIR/$GPU-$PORT.pid"; LOG="$RUN_DIR/$GPU-$PORT.log"
URL="http://127.0.0.1:$PORT"

# fd 7: held only while starting/stopping. fd 8: shared by every run using the
# server; whoever can take it exclusively on exit is the last one.
exec 7>"$RUN_DIR/$GPU-$PORT.start" 8>"$RUN_DIR/$GPU-$PORT.users"

server_pid() { # prints the pid only if it is still our server
  local pid; pid="$(cat "$PID_FILE" 2>/dev/null)" || return 1
  [[ $pid =~ ^[0-9]+$ && "$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null)" == *"ollama serve "* ]] || return 1
  echo "$pid"
}
server_up() { curl -fsS -m 2 "$URL/api/version" >/dev/null 2>&1; }

stop_if_last() {
  local pid i
  flock 7
  if flock -n -x 8 && pid="$(server_pid)"; then
    kill "$pid" 2>/dev/null || true
    for ((i = 0; i < 100; i++)); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null
    rm -f "$PID_FILE"
    info "Stopped the temporary $GPU server."
  fi
  return 0
}

start_server() {
  local -a env=("OLLAMA_HOST=127.0.0.1:$PORT" "OLLAMA_MODELS=$MODELS"
                "OLLAMA_NOPRUNE=1") # never clean up the store shared with the main service
  local line f="$CONFIG_DIR/$GPU.env"
  while IFS= read -r line; do env+=("$line"); done < <(gpu_env "$GPU" "$VALID_IDS")
  if [[ -r $f ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      if [[ $line =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then env+=("$line"); fi
    done <"$f"
  fi

  info "Starting a temporary $GPU server on port $PORT..."
  # setsid: Ctrl+C in the chat must not reach the server.
  setsid env "${env[@]}" ollama serve >"$LOG" 2>&1 </dev/null 7>&- 8>&- &
  local pid=$! i libs=""
  echo "$pid" >"$PID_FILE"
  for ((i = 0; i < READY_TIMEOUT * 5; i++)); do
    kill -0 "$pid" 2>/dev/null || { tail -n 5 "$LOG" >&2; die "The $GPU server exited. Full log: $LOG"; }
    libs="$(grep 'msg="inference compute"' "$LOG" | grep -oE 'library=[A-Za-z0-9_]+' | cut -d= -f2 | sort -u | tr '\n' ' ')" || true
    [[ -n $libs ]] && server_up && break
    sleep 0.2
  done
  [[ $libs == "$WANT_LIB " ]] || die "The server does not run on $WANT_LIB only (reported: ${libs:-nothing}). Full log: $LOG"
  ok "Server ready, using $WANT_LIB only."
}

flock 7
flock -s 8
trap stop_if_last EXIT
if server_pid >/dev/null && server_up; then
  info "Reusing the temporary $GPU server on port $PORT."
elif server_up; then
  die "Port $PORT is already used by another server. Set OLLAMA_${GPU^^}_PORT to a free port."
else
  start_server
fi
flock -u 7

rc=0
OLLAMA_HOST="$URL" ollama run "$@" 7>&- 8>&- || rc=$?
exit "$rc"
