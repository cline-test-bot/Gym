#!/usr/bin/env bash
# One-time setup for running AutomationBench locally against the NVIDIA inference gateway.
#
# Does, in order:
#   1. Creates/syncs the repo-root venv (the `gym` CLI).
#   2. Writes <repo>/env.yaml with the gateway base URL + API key (gitignored, chmod 600).
#   3. Verifies the gateway accepts the key.
#   4. Pre-warms the per-server venvs (verifiers_agent + inference_provider). Slow the first time:
#      verifiers_agent installs verifiers 0.3.0 and the AutomationBench package.
#   5. Materializes the 600-task benchmark JSONL from the installed AutomationBench package.
#
# Usage:
#   NVIDIA_API_KEY=nvapi-... ./benchmarks/automationbench/scripts/setup.sh [flags]
#
# Flags:
#   --skip-venv        Don't touch the root venv (assume `uv sync` already ran).
#   --skip-prefetch    Don't pre-warm server venvs (they'd be built on first `gym env start`).
#   --skip-prepare     Don't materialize the 600-task benchmark set.
#   --force-prepare    Regenerate the benchmark JSONL even if it already exists.
#
# Safe to re-run: every step is idempotent.

# shellcheck source=_common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

SKIP_VENV=false
SKIP_PREFETCH=false
SKIP_PREPARE=false
FORCE_PREPARE=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-venv)     SKIP_VENV=true ;;
        --skip-prefetch) SKIP_PREFETCH=true ;;
        --skip-prepare)  SKIP_PREPARE=true ;;
        --force-prepare) FORCE_PREPARE=true ;;
        -h|--help)       sed -n '2,26p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *)               die "Unknown flag: $1 (see --help)" ;;
    esac
    shift
done

require_cmd curl
require_cmd jq
cd "$GYM_ROOT"

# ---------------------------------------------------------------------------
# 1. Root venv
# ---------------------------------------------------------------------------
if $SKIP_VENV; then
    log "[1/5] Skipping root venv (--skip-venv)."
else
    require_cmd uv
    log "[1/5] Syncing the repo-root venv (uv fetches Python 3.13 if needed)..."
    [[ -d "${GYM_ROOT}/.venv" ]] || uv venv
    uv sync --extra dev
fi
require_gym
log "gym CLI: $("$GYM_BIN" --version 2>/dev/null | head -n 1 || echo "$GYM_BIN")"

# ---------------------------------------------------------------------------
# 2. env.yaml
# ---------------------------------------------------------------------------
BASE_URL="$(ab_base_url)"

if [[ -f "$AB_ENV_YAML" ]]; then
    log "[2/5] ${AB_ENV_YAML} already exists; leaving it alone."
    if ! ab_env_yaml_get policy_base_url >/dev/null; then
        warn "env.yaml has no \`policy_base_url\`. Add:  policy_base_url: ${BASE_URL}"
    fi
    if ! ab_env_yaml_get policy_api_key >/dev/null && [[ -z "${NVIDIA_API_KEY:-}${AB_API_KEY:-}" ]]; then
        warn "env.yaml has no \`policy_api_key\` and NVIDIA_API_KEY is unset."
    fi
else
    KEY="$(ab_require_api_key)"
    log "[2/5] Writing ${AB_ENV_YAML} (gitignored, mode 600)..."
    (
        umask 077
        cat >"$AB_ENV_YAML" <<YAML
# NeMo Gym credentials for the NVIDIA inference gateway.
# The model catalog UI lives at https://inference.nvidia.com; its OpenAI-compatible
# API is the host below. Gitignored — never commit this file.
policy_base_url: ${BASE_URL}
policy_api_key: ${KEY}
# Left blank on purpose: run_eval.sh sets the model per run via \`--model\`.
policy_model_name: ""
YAML
    )
    chmod 600 "$AB_ENV_YAML"
fi

# ---------------------------------------------------------------------------
# 3. Credentials
# ---------------------------------------------------------------------------
log "[3/5] Checking ${BASE_URL}/models ..."
ab_check_credentials
NUM_MODELS="$(curl -sS --max-time 30 -H "Authorization: Bearer $(ab_require_api_key)" \
    "${BASE_URL}/models" | jq -r '.data | length' 2>/dev/null || echo "?")"
log "Gateway reachable; ${NUM_MODELS} models visible. List them with: ${AB_SCRIPT_DIR}/list_models.sh"

# ---------------------------------------------------------------------------
# 4. Per-server venvs
# ---------------------------------------------------------------------------
if $SKIP_PREFETCH; then
    log "[4/5] Skipping venv pre-warm (--skip-prefetch)."
else
    log "[4/5] Pre-warming server venvs (verifiers 0.3.0 + AutomationBench — several minutes on a cold cache)..."
    "$GYM_BIN" env prefetch \
        --benchmark automationbench \
        --model-type inference_provider
fi

VF_PY="${GYM_ROOT}/responses_api_agents/verifiers_agent/.venv/bin/python"
if [[ -x "$VF_PY" ]]; then
    VF_VER="$("$VF_PY" -c 'import verifiers; print(verifiers.__version__)' 2>/dev/null || echo unknown)"
    log "verifiers_agent venv ready (verifiers ${VF_VER})."
else
    warn "verifiers_agent venv not found at ${VF_PY}; benchmark preparation will fall back to the root venv."
fi

# ---------------------------------------------------------------------------
# 5. Benchmark data
# ---------------------------------------------------------------------------
if $SKIP_PREPARE; then
    log "[5/5] Skipping benchmark preparation (--skip-prepare)."
else
    if [[ -f "$AB_BENCHMARK_JSONL" ]] && ! $FORCE_PREPARE; then
        log "[5/5] ${AB_BENCHMARK_JSONL} already exists ($(wc -l <"$AB_BENCHMARK_JSONL") tasks). Pass --force-prepare to regenerate."
    else
        log "[5/5] Materializing the AutomationBench task set..."
        if $FORCE_PREPARE; then
            # prepare.py picks the verifiers venv interpreter for its subprocess itself, so the
            # root venv's python is the right thing to drive it with.
            "${GYM_ROOT}/.venv/bin/python" "${GYM_ROOT}/benchmarks/automationbench/prepare.py" --force
        else
            "$GYM_BIN" eval prepare --benchmark automationbench
        fi
    fi

    [[ -f "$AB_BENCHMARK_JSONL" ]] || die "Preparation did not produce ${AB_BENCHMARK_JSONL}."
    NUM_TASKS="$(wc -l <"$AB_BENCHMARK_JSONL")"
    log "Benchmark set: ${NUM_TASKS} tasks -> ${AB_BENCHMARK_JSONL}"
    if [[ "$NUM_TASKS" -ne 600 ]]; then
        warn "Expected 600 scored tasks (six domains x 100). Got ${NUM_TASKS}."
        warn "prepare.py calls create_dataset.py without --env-args, so the row set comes from the"
        warn "AutomationBench package defaults rather than config.yaml's \`domains: all, toolset: api\`."
        warn "Compare against the config before reporting a headline pass rate."
    fi
fi

log "Setup complete."
cat >&2 <<EOF

Next:
  ${AB_SCRIPT_DIR}/list_models.sh                  # see what the gateway serves
  ${AB_SCRIPT_DIR}/run_eval.sh <model> --smoke     # 5 tasks, end-to-end sanity check
  ${AB_SCRIPT_DIR}/run_eval.sh <model>             # full run
EOF
