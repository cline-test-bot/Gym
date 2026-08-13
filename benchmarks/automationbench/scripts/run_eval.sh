#!/usr/bin/env bash
# Collect AutomationBench trajectories locally for one model served by the NVIDIA inference gateway.
#
# Starts the Gym servers (verifiers_agent harness + inference_provider model server) on this
# machine, drives rollout collection against them, tears them down, and prints a score summary.
# Only the LLM calls leave the box; the 47 simulated SaaS tools and the verifier run locally.
#
# Usage:
#   ./benchmarks/automationbench/scripts/run_eval.sh <model> [flags]
#
# Examples:
#   run_eval.sh openai/openai/gpt-5.2 --smoke
#   run_eval.sh openai/openai/gpt-5.2 --concurrency 32
#   run_eval.sh azure/openai/gpt-5.5 --max-tokens 4096 --tag published-settings
#   run_eval.sh openai/openai/gpt-5.2 --resume            # continue an interrupted run
#
# Flags:
#   --smoke                 5-row example set instead of the full benchmark set.
#   --limit N               Cap the number of tasks.
#   --num-repeats N         Rollouts per task (default 1; use >1 for mean@k).
#   --concurrency N         Concurrent tasks (default 16, or $AB_CONCURRENCY).
#   --model-concurrency N   Concurrent gateway requests (default: 2x --concurrency).
#   --max-tokens N          Max output tokens per turn. Unset = the benchmark config's 32768.
#                           The published score table used 4096.
#   --max-steps N           Max agent turns. Unset = the benchmark config's 50.
#   --reasoning-effort E    Sent as extra_body.reasoning_effort (low|medium|high|...). Reasoning
#                           models only; the gateway rejects it for models that don't take it.
#   --temperature F         Sampling temperature (default: config's 1.0).
#   --top-p F               Nucleus sampling top-p (default: config's 1.0).
#   --input PATH            Explicit input JSONL (overrides --smoke).
#   --tag NAME              Suffix the run directory, so variants don't overwrite each other.
#   --resume                Reuse completed rollouts in the existing run directory.
#   --keep-servers          Leave the servers running after collection (for debugging).
#   --use-running-servers   Attach to servers already started elsewhere; don't start or stop any.
#   --startup-timeout N     Seconds to wait for servers to come up (default 1800; a cold venv
#                           build is slow — run setup.sh first to avoid it).
#   --dry-run               Print the commands that would run, then exit.
#
# Output lands in $AB_RESULTS_DIR/<model-slug>__<label>/ :
#   rollouts.jsonl                     one trajectory per rollout (Responses API items)
#   rollouts_materialized_inputs.jsonl the exact inputs dispatched
#   rollouts_aggregate_metrics.json    Gym's reward aggregation
#   rollouts_failures.jsonl            rollouts that errored out, if any
#   summary.json / summary.txt         AutomationBench pass rate + partial credit
#   run_meta.json                      what was run, with what settings
#   logs/                              per-server logs, plus servers.log and collect.log

# shellcheck source=_common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

require_cmd curl
require_cmd jq

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
[[ $# -ge 1 ]] || { sed -n '2,46p' "${BASH_SOURCE[0]}"; exit 2; }
case "$1" in -h|--help) sed -n '2,46p' "${BASH_SOURCE[0]}"; exit 0 ;; esac

MODEL="$1"; shift
[[ "$MODEL" != -* ]] || die "First argument must be a model id, got '${MODEL}'. See --help."

SMOKE=false
LIMIT=""
NUM_REPEATS=""
CONCURRENCY="${AB_CONCURRENCY:-16}"
MODEL_CONCURRENCY=""
MAX_TOKENS=""
MAX_STEPS=""
REASONING_EFFORT=""
TEMPERATURE=""
TOP_P=""
INPUT_JSONL=""
TAG=""
RESUME=false
KEEP_SERVERS=false
USE_RUNNING_SERVERS=false
STARTUP_TIMEOUT=1800
DRY_RUN=false

need_value() { [[ -n "${2:-}" ]] || die "$1 requires a value."; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --smoke)               SMOKE=true ;;
        --limit)               need_value "$1" "${2:-}"; LIMIT="$2"; shift ;;
        --num-repeats)         need_value "$1" "${2:-}"; NUM_REPEATS="$2"; shift ;;
        --concurrency)         need_value "$1" "${2:-}"; CONCURRENCY="$2"; shift ;;
        --model-concurrency)   need_value "$1" "${2:-}"; MODEL_CONCURRENCY="$2"; shift ;;
        --max-tokens)          need_value "$1" "${2:-}"; MAX_TOKENS="$2"; shift ;;
        --max-steps)           need_value "$1" "${2:-}"; MAX_STEPS="$2"; shift ;;
        --reasoning-effort)    need_value "$1" "${2:-}"; REASONING_EFFORT="$2"; shift ;;
        --temperature)         need_value "$1" "${2:-}"; TEMPERATURE="$2"; shift ;;
        --top-p)               need_value "$1" "${2:-}"; TOP_P="$2"; shift ;;
        --input)               need_value "$1" "${2:-}"; INPUT_JSONL="$2"; shift ;;
        --tag)                 need_value "$1" "${2:-}"; TAG="$2"; shift ;;
        --startup-timeout)     need_value "$1" "${2:-}"; STARTUP_TIMEOUT="$2"; shift ;;
        --resume)              RESUME=true ;;
        --keep-servers)        KEEP_SERVERS=true ;;
        --use-running-servers) USE_RUNNING_SERVERS=true ;;
        --dry-run)             DRY_RUN=true ;;
        -h|--help)             sed -n '2,46p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *)                     die "Unknown flag: $1 (see --help)" ;;
    esac
    shift
done

: "${MODEL_CONCURRENCY:=$(( CONCURRENCY * 2 ))}"

cd "$GYM_ROOT"

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
if [[ -n "$INPUT_JSONL" ]]; then
    LABEL="custom"
elif $SMOKE; then
    INPUT_JSONL="$AB_EXAMPLE_JSONL"
    LABEL="smoke"
else
    INPUT_JSONL="$AB_BENCHMARK_JSONL"
    LABEL="full"
fi
[[ -n "$TAG" ]] && LABEL="${LABEL}-$(ab_slug "$TAG")"

[[ -f "$INPUT_JSONL" ]] || die "Input not found: ${INPUT_JSONL}
Run ${AB_SCRIPT_DIR}/setup.sh to materialize the benchmark set, or pass --smoke for the 5-row example."

SLUG="$(ab_slug "$MODEL")"
RUN_DIR="${AB_RESULTS_DIR}/${SLUG}__${LABEL}"
LOG_DIR="${RUN_DIR}/logs"
ROLLOUTS="${RUN_DIR}/rollouts.jsonl"
SERVER_LOG="${LOG_DIR}/servers.log"
COLLECT_LOG="${LOG_DIR}/collect.log"

# Handshake for sweep_models.sh: the run directory depends on flags, so hand back the resolved
# path rather than making callers re-derive the labelling rules.
[[ -n "${AB_RUN_DIR_OUT:-}" ]] && printf '%s\n' "$RUN_DIR" >"$AB_RUN_DIR_OUT"

BASE_URL="$(ab_base_url)"
NUM_TASKS="$(wc -l <"$INPUT_JSONL")"
[[ -n "$LIMIT" ]] && NUM_TASKS="$(( LIMIT < NUM_TASKS ? LIMIT : NUM_TASKS ))"

# ---------------------------------------------------------------------------
# Command construction
# ---------------------------------------------------------------------------
AGENT_PATH="${AB_AGENT_NAME}.responses_api_agents.verifiers_agent"
MODEL_PATH="policy_model.responses_api_models.inference_provider"

START_CMD=(
    "$GYM_BIN" env start
    --benchmark automationbench
    --model-type inference_provider
    --model "$MODEL"
    --model-url "$BASE_URL"
    "+head_server.host=127.0.0.1"
    "+head_server.port=${AB_HEAD_PORT}"
    "+skip_venv_if_present=true"
    "+nemo_gym_log_dir=${LOG_DIR}"
    "+${MODEL_PATH}.num_concurrent_requests=${MODEL_CONCURRENCY}"
    # The agent config ships model_name: "" (the model server rewrites it anyway). Setting it
    # stamps the model into every trajectory, so rollouts self-identify later.
    "+${AGENT_PATH}.model_name=${MODEL}"
)

# Keep the key out of `ps` when env.yaml already carries it; fall back to the flag otherwise.
if ! ab_env_yaml_get policy_api_key >/dev/null; then
    KEY="$(ab_require_api_key)"
    warn "No policy_api_key in env.yaml — passing the key on the command line, where it is visible in \`ps\`."
    warn "Run ${AB_SCRIPT_DIR}/setup.sh once to store it in env.yaml (mode 600) instead."
    START_CMD+=(--model-api-key "$KEY")
fi

[[ -n "$REASONING_EFFORT" ]] && START_CMD+=("+${MODEL_PATH}.extra_body.reasoning_effort=${REASONING_EFFORT}")
[[ -n "$MAX_TOKENS" ]]       && START_CMD+=("+${AGENT_PATH}.max_tokens=${MAX_TOKENS}")
[[ -n "$MAX_STEPS" ]]        && START_CMD+=("+${AGENT_PATH}.vf_env_args.max_steps=${MAX_STEPS}")
[[ -n "$TEMPERATURE" ]]      && START_CMD+=("+${AGENT_PATH}.temperature=${TEMPERATURE}")
[[ -n "$TOP_P" ]]            && START_CMD+=("+${AGENT_PATH}.top_p=${TOP_P}")

COLLECT_CMD=(
    "$GYM_BIN" eval run --no-serve
    --agent "$AB_AGENT_NAME"
    --input "$INPUT_JSONL"
    --output "$ROLLOUTS"
    --concurrency "$CONCURRENCY"
    "+head_server.host=127.0.0.1"
    "+head_server.port=${AB_HEAD_PORT}"
)
[[ -n "$LIMIT" ]]       && COLLECT_CMD+=(--limit "$LIMIT")
[[ -n "$NUM_REPEATS" ]] && COLLECT_CMD+=(--num-repeats "$NUM_REPEATS")
$RESUME                 && COLLECT_CMD+=(--resume)

if $DRY_RUN; then
    printf '%s\n' "# servers"; printf '%q ' "${START_CMD[@]}"; printf '\n\n'
    printf '%s\n' "# collection"; printf '%q ' "${COLLECT_CMD[@]}"; printf '\n'
    exit 0
fi

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
require_gym

log "Model:       ${MODEL}"
log "Gateway:     ${BASE_URL}"
log "Tasks:       ${NUM_TASKS}${NUM_REPEATS:+ x ${NUM_REPEATS} repeats} from $(basename "$INPUT_JSONL")"
log "Concurrency: ${CONCURRENCY} tasks / ${MODEL_CONCURRENCY} gateway requests"
log "Run dir:     ${RUN_DIR}"

ab_check_credentials

mkdir -p "$LOG_DIR"
if [[ -f "$ROLLOUTS" ]] && ! $RESUME; then
    warn "${ROLLOUTS} exists and --resume was not passed; rollout collection will clear it."
fi

# ---------------------------------------------------------------------------
# Servers
# ---------------------------------------------------------------------------
SERVER_PID=""
cleanup() {
    local rc=$?
    if [[ -n "$SERVER_PID" ]] && ! $KEEP_SERVERS; then
        ab_stop_servers "$SERVER_PID"
    fi
    return $rc
}
trap cleanup EXIT INT TERM

if $USE_RUNNING_SERVERS; then
    ab_head_server_is_up || die "--use-running-servers was passed but nothing answers on port ${AB_HEAD_PORT}."
    log "Attaching to the servers already running on port ${AB_HEAD_PORT}."
    warn "Their configured model is whatever they were started with — '${MODEL}' is not applied."
else
    if ab_head_server_is_up; then
        die "Something is already serving on port ${AB_HEAD_PORT}. Stop it, set AB_HEAD_PORT to a free port, or pass --use-running-servers."
    fi

    log "Starting servers (logs: ${SERVER_LOG})..."
    # `set -m` is load-bearing, not cosmetic. Without job control a non-interactive shell sets
    # SIGINT to SIG_IGN in background children; Python then keeps SIG_IGN instead of installing its
    # own handler, so `kill -INT` never reaches `gym env start`'s KeyboardInterrupt shutdown and the
    # child servers outlive the eventual SIGTERM. Job control also gives the job its own process
    # group, which is what ab_stop_servers escalates against.
    set -m
    "${START_CMD[@]}" >"$SERVER_LOG" 2>&1 &
    SERVER_PID=$!
    set +m

    if ! bash "$AB_WAIT_FOR_SERVERS" "$SERVER_PID" "$AB_HEAD_PORT" "$STARTUP_TIMEOUT"; then
        warn "Servers did not come up. Last 60 lines of ${SERVER_LOG}:"
        tail -n 60 "$SERVER_LOG" >&2 || true
        die "Server startup failed."
    fi
fi

# ---------------------------------------------------------------------------
# Collection
# ---------------------------------------------------------------------------
STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
log "Collecting trajectories (logs: ${COLLECT_LOG})..."

COLLECT_RC=0
"${COLLECT_CMD[@]}" 2>&1 | tee "$COLLECT_LOG" || COLLECT_RC="${PIPESTATUS[0]}"
FINISHED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

if [[ "$COLLECT_RC" -ne 0 ]]; then
    warn "Rollout collection exited ${COLLECT_RC}. Partial results (if any) are in ${ROLLOUTS}."
fi

if ! $KEEP_SERVERS && [[ -n "$SERVER_PID" ]]; then
    ab_stop_servers "$SERVER_PID"
    SERVER_PID=""
fi

# ---------------------------------------------------------------------------
# Metadata + summary
# ---------------------------------------------------------------------------
jq -n \
    --arg model "$MODEL" \
    --arg base_url "$BASE_URL" \
    --arg input "$INPUT_JSONL" \
    --arg label "$LABEL" \
    --arg started_at "$STARTED_AT" \
    --arg finished_at "$FINISHED_AT" \
    --arg git_sha "$(git -C "$GYM_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)" \
    --argjson tasks "$NUM_TASKS" \
    --argjson concurrency "$CONCURRENCY" \
    --argjson model_concurrency "$MODEL_CONCURRENCY" \
    --argjson collect_exit_code "$COLLECT_RC" \
    --arg num_repeats "${NUM_REPEATS:-1}" \
    --arg max_tokens "${MAX_TOKENS:-config-default(32768)}" \
    --arg max_steps "${MAX_STEPS:-config-default(50)}" \
    --arg reasoning_effort "${REASONING_EFFORT:-provider-default}" \
    --arg temperature "${TEMPERATURE:-config-default(1.0)}" \
    --arg top_p "${TOP_P:-config-default(1.0)}" \
    '$ARGS.named' >"${RUN_DIR}/run_meta.json"

if [[ -s "$ROLLOUTS" ]]; then
    "${AB_SCRIPT_DIR}/summarize.sh" "$ROLLOUTS" --model "$MODEL" | tee "${RUN_DIR}/summary.txt"
    "${AB_SCRIPT_DIR}/summarize.sh" "$ROLLOUTS" --model "$MODEL" --json >"${RUN_DIR}/summary.json"
else
    warn "No rollouts were written to ${ROLLOUTS}."
fi

log "Artifacts: ${RUN_DIR}"
exit "$COLLECT_RC"
