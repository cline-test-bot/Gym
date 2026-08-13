#!/usr/bin/env bash
# Run AutomationBench across several gateway models, one after another, then print a leaderboard.
#
# Sequential on purpose: each model needs its own server start (the model server binds its model id
# at startup), and running them concurrently would just contend for the same gateway rate limit.
#
# Usage:
#   ./benchmarks/automationbench/scripts/sweep_models.sh <model> [<model> ...] [-- <run_eval flags>]
#
# Examples:
#   sweep_models.sh openai/openai/gpt-5.2 azure/openai/gpt-5.5 -- --smoke
#   sweep_models.sh openai/openai/gpt-5.2 azure/openai/gpt-5.5 -- --limit 100 --concurrency 32
#   sweep_models.sh $(list_models.sh gpt-5 | tr '\n' ' ')
#
# A model that fails does not stop the sweep; its row shows the failure and the run continues.

# shellcheck source=_common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

require_cmd jq

MODELS=()
EVAL_FLAGS=()
SEEN_SEPARATOR=false

for arg in "$@"; do
    if ! $SEEN_SEPARATOR; then
        case "$arg" in
            --)        SEEN_SEPARATOR=true; continue ;;
            -h|--help) sed -n '2,16p' "${BASH_SOURCE[0]}"; exit 0 ;;
            -*)        die "Model names come first; run_eval flags go after \`--\`. Got '${arg}'. See --help." ;;
        esac
        MODELS+=("$arg")
    else
        EVAL_FLAGS+=("$arg")
    fi
done

if [[ ${#MODELS[@]} -eq 0 ]]; then
    sed -n '2,16p' "${BASH_SOURCE[0]}"
    exit 2
fi

require_gym
ab_check_credentials

log "Sweeping ${#MODELS[@]} model(s): ${MODELS[*]}"
[[ ${#EVAL_FLAGS[@]} -gt 0 ]] && log "run_eval flags: ${EVAL_FLAGS[*]}"

SUMMARIES=()
FAILED=()

RUN_DIR_FILE="$(mktemp)"
trap 'rm -f "$RUN_DIR_FILE"' EXIT

for model in "${MODELS[@]}"; do
    printf '\n'
    log "───────────────────────────────────────────────────────────"
    log "Model ${model}"
    log "───────────────────────────────────────────────────────────"

    : >"$RUN_DIR_FILE"
    if AB_RUN_DIR_OUT="$RUN_DIR_FILE" "${AB_SCRIPT_DIR}/run_eval.sh" "$model" "${EVAL_FLAGS[@]+"${EVAL_FLAGS[@]}"}"; then
        :
    else
        warn "run_eval.sh failed for ${model} (exit $?); continuing with the rest of the sweep."
        FAILED+=("$model")
    fi

    # run_eval.sh reports the run directory it chose, so the labelling rules live in one place.
    run_dir="$(head -n 1 "$RUN_DIR_FILE" 2>/dev/null || true)"
    if [[ -n "$run_dir" && -f "${run_dir}/summary.json" ]]; then
        SUMMARIES+=("${run_dir}/summary.json")
    else
        warn "No summary.json for ${model}${run_dir:+ (expected in ${run_dir})}; it will be missing from the leaderboard."
    fi
done

printf '\n'
log "═══════════════════════════════════════════════════════════"
log "Sweep results"
log "═══════════════════════════════════════════════════════════"

if [[ ${#SUMMARIES[@]} -eq 0 ]]; then
    die "No summaries were produced. Check the per-run logs under ${AB_RESULTS_DIR}."
fi

LEADERBOARD="$(jq -s 'unique_by(.model) | sort_by(-.pass_rate)' "${SUMMARIES[@]}")"

printf '%-46s %10s %10s %8s %8s\n' "MODEL" "PASS RATE" "PARTIAL" "TASKS" "TURNS"
jq -r '.[] | [.model, (.pass_rate * 100), .partial_credit, .tasks, .mean_turns] | @tsv' <<<"$LEADERBOARD" \
    | while IFS=$'\t' read -r model pass partial tasks turns; do
        printf '%-46s %9.2f%% %10.4f %8s %8.2f\n' "$model" "$pass" "$partial" "$tasks" "$turns"
    done

LEADERBOARD_FPATH="${AB_RESULTS_DIR}/leaderboard.json"
printf '%s\n' "$LEADERBOARD" >"$LEADERBOARD_FPATH"
log "Leaderboard written to ${LEADERBOARD_FPATH}"

if [[ ${#FAILED[@]} -gt 0 ]]; then
    warn "Models whose run exited non-zero: ${FAILED[*]}"
    exit 1
fi
