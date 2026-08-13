#!/usr/bin/env bash
# Score an AutomationBench rollouts JSONL.
#
# Gym's own <output>_aggregate_metrics.json only aggregates top-level numeric fields, and
# AutomationBench's metrics live under `response.metrics`, so `mean/reward` there is partial
# credit, not the pass rate. This reads the metrics directly.
#
# `task_completed_correctly` is the official pass rate: 1.0 only when every assertion passes.
# `partial_credit` is the fraction of assertions satisfied, and equals `reward`.
#
# Usage:
#   ./benchmarks/automationbench/scripts/summarize.sh <rollouts.jsonl> [--model NAME] [--json]

# shellcheck source=_common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

require_cmd jq

ROLLOUTS=""
MODEL=""
AS_JSON=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --model)   MODEL="${2:?--model requires a value}"; shift ;;
        --json)    AS_JSON=true ;;
        -h|--help) sed -n '2,14p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *)         ROLLOUTS="$1" ;;
    esac
    shift
done

[[ -n "$ROLLOUTS" ]] || die "Usage: $(basename "${BASH_SOURCE[0]}") <rollouts.jsonl> [--model NAME] [--json]"
[[ -f "$ROLLOUTS" ]] || die "No such file: ${ROLLOUTS}"
[[ -s "$ROLLOUTS" ]] || die "${ROLLOUTS} is empty — no rollouts were collected."

[[ -n "$MODEL" ]] || MODEL="$(jq -r 'select((.response.model // "") != "") | .response.model' "$ROLLOUTS" 2>/dev/null | head -n 1 || true)"
[[ -n "$MODEL" ]] || MODEL="unknown"

FAILURES_FPATH="${ROLLOUTS%.jsonl}_failures.jsonl"
NUM_FAILURES=0
[[ -f "$FAILURES_FPATH" ]] && NUM_FAILURES="$(wc -l <"$FAILURES_FPATH")"

# Project each rollout down to its scalars first so the slurp below stays small: full trajectories
# are megabytes apiece and a 600-task run would otherwise be held in memory all at once.
SUMMARY="$(
    jq -c '{
        task:    ._ng_task_index,
        reward:  (.reward // 0),
        metrics: (.response.metrics // {}),
        errored: ((.response.error // null) != null)
    }' "$ROLLOUTS" \
    | jq -s \
        --arg model "$MODEL" \
        --argjson failed "$NUM_FAILURES" '
        def mean: if length == 0 then null else (add / length) end;
        def r4: if . == null then null else (. * 10000 | round) / 10000 end;

        . as $rows
        | ($rows | group_by(.task)) as $tasks
        | {
            model:            $model,
            rollouts:         ($rows | length),
            tasks:            ($tasks | length),
            failed_rollouts:  $failed,
            errored_rollouts: ($rows | map(select(.errored)) | length),
            unscored_rollouts:($rows | map(select(.metrics == {})) | length),

            # mean-over-tasks of mean-over-rollouts, so repeats do not skew tasks with more of them
            pass_rate:        ($tasks | map(map(.metrics.task_completed_correctly // 0) | mean) | mean | r4),
            partial_credit:   ($tasks | map(map(.metrics.partial_credit // 0) | mean) | mean | r4),
            mean_reward:      ($rows | map(.reward) | mean | r4),

            solved_by_any_rollout: ($tasks | map(select(any(.[]; (.metrics.task_completed_correctly // 0) > 0))) | length),
            mean_turns:       ($rows | map(.metrics.num_turns // 0) | mean | r4),
            mean_tool_calls:  ($rows | map(.metrics.total_tool_calls // 0) | mean | r4)
        }'
)"

if $AS_JSON; then
    jq . <<<"$SUMMARY"
    exit 0
fi

read -r ROLLOUT_COUNT TASK_COUNT PASS_PCT PARTIAL REWARD TURNS TOOLS SOLVED_ANY ERRORED UNSCORED < <(
    jq -r '[.rollouts, .tasks, (.pass_rate * 100), .partial_credit, .mean_reward,
            .mean_turns, .mean_tool_calls, .solved_by_any_rollout,
            .errored_rollouts, .unscored_rollouts] | @tsv' <<<"$SUMMARY"
)

printf 'AutomationBench — %s\n' "$MODEL"
printf '  rollouts            %s over %s tasks\n' "$ROLLOUT_COUNT" "$TASK_COUNT"
printf '  pass rate           %.2f%%   (task_completed_correctly — the headline metric)\n' "$PASS_PCT"
printf '  partial credit      %.4f   (fraction of assertions satisfied)\n' "$PARTIAL"
printf '  mean reward         %.4f   (equals partial credit by config)\n' "$REWARD"
printf '  mean turns          %.2f\n' "$TURNS"
printf '  mean tool calls     %.2f\n' "$TOOLS"

if [[ "$ROLLOUT_COUNT" -ne "$TASK_COUNT" ]]; then
    printf '  solved at least once %s / %s tasks\n' "$SOLVED_ANY" "$TASK_COUNT"
fi
if [[ "$ERRORED" -gt 0 || "$UNSCORED" -gt 0 || "$NUM_FAILURES" -gt 0 ]]; then
    printf '  problems            %s errored, %s unscored, %s in the failures sidecar\n' \
        "$ERRORED" "$UNSCORED" "$NUM_FAILURES"
fi
printf '  source              %s\n' "$ROLLOUTS"
