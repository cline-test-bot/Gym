# shellcheck shell=bash
# Shared helpers for the AutomationBench eval scripts. Source this; do not execute it.
#
# Environment knobs (all optional, all overridable per-invocation):
#   AB_BASE_URL       OpenAI-compatible base URL of the NVIDIA inference gateway.
#                     Default: https://inference-api.nvidia.com/v1  (the API behind the
#                     https://inference.nvidia.com model catalog, which is a browser UI only).
#   NVIDIA_API_KEY    API key issued from the catalog. Falls back to AB_API_KEY, then to
#                     `policy_api_key` in <repo>/env.yaml.
#   GYM_BIN           Path to the gym CLI. Default: <repo>/.venv/bin/gym
#   AB_RESULTS_DIR    Where run directories are written. Default: <repo>/results/automationbench
#   AB_HEAD_PORT      Gym head-server port. Default: 11000 (Gym's own default).

set -Eeuo pipefail

AB_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GYM_ROOT="$(cd "${AB_SCRIPT_DIR}/../../.." && pwd)"

: "${GYM_BIN:=${GYM_ROOT}/.venv/bin/gym}"
# Captured before defaulting so ab_base_url can tell "user exported it" from "we filled it in".
AB_BASE_URL_FROM_ENV="${AB_BASE_URL:-}"
: "${AB_BASE_URL:=https://inference-api.nvidia.com/v1}"
: "${AB_RESULTS_DIR:=${GYM_ROOT}/results/automationbench}"
: "${AB_HEAD_PORT:=11000}"

AB_ENV_YAML="${GYM_ROOT}/env.yaml"
AB_AGENT_NAME="automationbench_benchmark_agent"
AB_BENCHMARK_JSONL="${GYM_ROOT}/benchmarks/automationbench/data/automationbench_benchmark.jsonl"
AB_EXAMPLE_JSONL="${GYM_ROOT}/benchmarks/automationbench/data/example.jsonl"
AB_WAIT_FOR_SERVERS="${GYM_ROOT}/scripts/wait_for_servers.sh"

if [[ -t 2 ]]; then
    AB_C_INFO=$'\033[1;36m'; AB_C_WARN=$'\033[1;33m'; AB_C_ERR=$'\033[1;31m'; AB_C_OFF=$'\033[0m'
else
    AB_C_INFO=""; AB_C_WARN=""; AB_C_ERR=""; AB_C_OFF=""
fi

log()  { printf '%s==>%s %s\n' "$AB_C_INFO" "$AB_C_OFF" "$*" >&2; }
warn() { printf '%swarn:%s %s\n' "$AB_C_WARN" "$AB_C_OFF" "$*" >&2; }
die()  { printf '%serror:%s %s\n' "$AB_C_ERR" "$AB_C_OFF" "$*" >&2; exit 1; }

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "\`$1\` is required but not on PATH."
}

require_gym() {
    [[ -x "$GYM_BIN" ]] || die "gym CLI not found at ${GYM_BIN}. Run: ${AB_SCRIPT_DIR}/setup.sh"
}

# Read a top-level scalar key out of env.yaml without needing a YAML parser.
# Handles `key: value`, `key: "value"` and `key: 'value'`.
ab_env_yaml_get() {
    local key="$1"
    [[ -f "$AB_ENV_YAML" ]] || return 1
    local value
    value="$(sed -n "s/^${key}:[[:space:]]*//p" "$AB_ENV_YAML" | head -n 1)"
    [[ -n "$value" ]] || return 1
    value="${value%%#*}"                              # strip trailing comment
    value="${value%"${value##*[![:space:]]}"}"        # strip trailing whitespace
    value="${value%\"}"; value="${value#\"}"
    value="${value%\'}"; value="${value#\'}"
    [[ -n "$value" ]] || return 1
    printf '%s' "$value"
}

# API key precedence: NVIDIA_API_KEY -> AB_API_KEY -> env.yaml:policy_api_key
ab_api_key() {
    if [[ -n "${NVIDIA_API_KEY:-}" ]]; then printf '%s' "$NVIDIA_API_KEY"; return 0; fi
    if [[ -n "${AB_API_KEY:-}" ]]; then printf '%s' "$AB_API_KEY"; return 0; fi
    ab_env_yaml_get policy_api_key
}

ab_require_api_key() {
    local key
    key="$(ab_api_key)" || die "No API key. Export NVIDIA_API_KEY=... (get one from https://inference.nvidia.com) or run ${AB_SCRIPT_DIR}/setup.sh to store it in env.yaml."
    printf '%s' "$key"
}

# Base URL precedence: exported AB_BASE_URL -> env.yaml:policy_base_url -> built-in default.
ab_base_url() {
    if [[ -n "$AB_BASE_URL_FROM_ENV" ]]; then printf '%s' "$AB_BASE_URL_FROM_ENV"; return 0; fi
    local from_yaml
    if from_yaml="$(ab_env_yaml_get policy_base_url)"; then printf '%s' "$from_yaml"; return 0; fi
    printf '%s' "$AB_BASE_URL"
}

# Turn a gateway model id (e.g. openai/openai/gpt-5.2) into a filesystem-safe slug.
ab_slug() { printf '%s' "$1" | sed 's#[^A-Za-z0-9._-]#_#g'; }

# Verify the gateway answers and the key is accepted. Prints nothing on success.
ab_check_credentials() {
    local base_url key http
    base_url="$(ab_base_url)"
    key="$(ab_require_api_key)"
    http="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 30 \
        -H "Authorization: Bearer ${key}" "${base_url}/models" || true)"
    case "$http" in
        200) return 0 ;;
        401|403) die "Gateway rejected the API key (HTTP ${http}) at ${base_url}/models. Check NVIDIA_API_KEY / env.yaml:policy_api_key." ;;
        000) die "Could not reach ${base_url}/models. Check network access to the gateway from this machine." ;;
        *)   warn "Unexpected HTTP ${http} from ${base_url}/models; continuing anyway." ;;
    esac
}

# Stop a backgrounded `gym env start`: SIGINT (its only clean shutdown path — `run_forever` catches
# KeyboardInterrupt and reaps the child servers), then escalate.
#
# The caller MUST have started the job under `set -m`. Without job control a non-interactive shell
# sets SIGINT to SIG_IGN in background children, Python inherits that and never installs a handler,
# and `kill -INT` is silently discarded — the escalation then kills the parent outright and orphans
# every child server. See run_eval.sh.
ab_stop_servers() {
    local pid="${1:-}" i
    [[ -n "$pid" ]] || return 0

    # Escalation and the final sweep target the process group, which is safe only when the job
    # leads one of its own (what `set -m` guarantees). Otherwise the group is this script's.
    local pgid own_group=false
    pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d '[:space:]')"
    [[ -n "$pgid" && "$pgid" == "$pid" ]] && own_group=true
    local target; $own_group && target="-${pgid}" || target="$pid"

    if kill -0 "$pid" 2>/dev/null; then
        log "Stopping Gym servers (pid ${pid})..."
        kill -INT "$pid" 2>/dev/null || true
        for i in $(seq 1 90); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done

        if kill -0 "$pid" 2>/dev/null; then
            warn "Servers ignored SIGINT after 90s; sending SIGTERM to ${target}."
            kill -TERM "$target" 2>/dev/null || true
            for i in $(seq 1 30); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
        fi
        if kill -0 "$pid" 2>/dev/null; then
            warn "Sending SIGKILL to ${target}."
            kill -KILL "$target" 2>/dev/null || true
        fi
    fi

    $own_group && ab_reap_process_group "$pgid"
    return 0
}

# Sweep anything left in the job's process group.
#
# `gym env start` spawns each server as `bash -c '... python app.py'`, so the python process is a
# grandchild. Its shutdown kills the bash wrappers after a 1s timeout but not the pythons, which
# get reparented to init and keep holding their ports for a couple of minutes. Harmless on its own,
# but a sweep would then race them for ports, so clear them out before returning.
ab_reap_process_group() {
    local pgid="$1" i
    pgrep -g "$pgid" >/dev/null 2>&1 || return 0

    warn "Reaping ${pgid}: Gym left server processes behind after shutdown."
    kill -TERM "-${pgid}" 2>/dev/null || true
    for i in $(seq 1 15); do pgrep -g "$pgid" >/dev/null 2>&1 || return 0; sleep 1; done

    warn "Process group ${pgid} survived SIGTERM; sending SIGKILL."
    kill -KILL "-${pgid}" 2>/dev/null || true
}

ab_head_server_is_up() {
    curl -sf --max-time 5 "http://127.0.0.1:${AB_HEAD_PORT}/server_instances" >/dev/null 2>&1
}
