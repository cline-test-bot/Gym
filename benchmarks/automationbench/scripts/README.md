# AutomationBench eval scripts — NVIDIA inference gateway

Bash wrappers for running [Zapier AutomationBench](https://github.com/zapier/AutomationBench)
locally against models served by the NVIDIA inference gateway.

Trajectory collection runs **on this machine**: the `verifiers_agent` harness, the 47 simulated
SaaS tools, and the verifier are all local processes. Only the LLM calls go out to the gateway.

The model catalog UI is at <https://inference.nvidia.com>; the OpenAI-compatible API behind it is
`https://inference-api.nvidia.com/v1`, which is what these scripts talk to. Override with
`AB_BASE_URL` if your key targets a different host.

## Quick start

```bash
export NVIDIA_API_KEY=nvapi-...                       # from https://inference.nvidia.com

./benchmarks/automationbench/scripts/setup.sh         # one-time; slow (builds the verifiers venv)
./benchmarks/automationbench/scripts/list_models.sh    # what your key can reach
./benchmarks/automationbench/scripts/run_eval.sh openai/openai/gpt-5.2 --smoke   # 5 tasks
./benchmarks/automationbench/scripts/run_eval.sh openai/openai/gpt-5.2           # full set
```

## Scripts

| Script | What it does |
|---|---|
| `setup.sh` | Root venv, `env.yaml`, credential check, per-server venvs, materializes the benchmark JSONL. Idempotent. |
| `list_models.sh` | `GET /v1/models` on the gateway. Optional substring filter. |
| `run_eval.sh` | One model, end to end: start servers → collect trajectories → tear down → score. |
| `sweep_models.sh` | `run_eval.sh` over several models in sequence, then a leaderboard. |
| `summarize.sh` | Score an existing rollouts JSONL. |
| `_common.sh` | Shared helpers. Sourced, not executed. |

## Output layout

`run_eval.sh` writes to `results/automationbench/<model-slug>__<label>/`:

```
rollouts.jsonl                      one trajectory per rollout, Responses API items
rollouts_materialized_inputs.jsonl  the exact inputs dispatched (feed to `gym eval profile`)
rollouts_aggregate_metrics.json     Gym's built-in reward aggregation
rollouts_failures.jsonl             rollouts that errored, if any
summary.json / summary.txt          AutomationBench pass rate + partial credit
run_meta.json                       model, settings, timings, git sha
logs/                               servers.log, collect.log, per-server logs
```

`results/` is gitignored, so nothing here lands in a commit.

## Reading the score

| metric | meaning |
|---|---|
| `pass_rate` | Mean of `task_completed_correctly` — 1.0 only when **every** assertion passes. This is the official number. |
| `partial_credit` | Fraction of assertions satisfied. Denser signal, equals `reward`. |
| `mean_reward` | Identical to `partial_credit`: the benchmark gives `task_completed_correctly` weight 0.0. |

Report `pass_rate`, not `reward`.

Gym's own `rollouts_aggregate_metrics.json` only aggregates **top-level** numeric fields, and
AutomationBench's metrics sit under `response.metrics`, so `mean/reward` there is partial credit.
That is why `summarize.sh` exists.

`benchmarks/automationbench/README.md` has reference scores (gpt-5.5 31.33%, claude-opus-4-7
23.62%, glm-5.2 14.83%) collected at 4096 max tokens per turn, one rollout per task. To reproduce
those settings, pass `--max-tokens 4096`; the benchmark config otherwise allows 32768. The public
leaderboard at zapier.com/benchmarks uses a different, held-out set at maximum reasoning effort and
is not directly comparable.

## Common adjustments

```bash
# Match the published score table
run_eval.sh <model> --max-tokens 4096 --tag published

# Push harder on the gateway (default: 16 tasks / 32 concurrent requests)
run_eval.sh <model> --concurrency 48 --model-concurrency 96

# Reasoning models: forwarded as extra_body.reasoning_effort
run_eval.sh <model> --reasoning-effort high

# mean@k
run_eval.sh <model> --num-repeats 4

# Pick up an interrupted run where it stopped
run_eval.sh <model> --resume

# See the exact gym commands without running anything
run_eval.sh <model> --dry-run
```

Anything not exposed as a flag can go straight into the config via Hydra overrides — see
`--dry-run` output for the shape of the paths.

## Notes and gotchas

- **`msg_empty` and "no trainable tokens" warnings are expected.** The agent appends a placeholder
  item and logs a warning when a rollout carries no token IDs. Token IDs only come from the
  `vllm_model` server; a hosted gateway never returns them. Scoring is unaffected — the metrics
  come from the verifier, not the trajectory. For training data you would need `vllm_model`.
- **Port 11000** is Gym's head server. `run_eval.sh` refuses to start if it is occupied; set
  `AB_HEAD_PORT` to run two evals side by side (they will still share the gateway rate limit).
- **The API key stays out of `ps`** when it lives in `env.yaml` (written mode 600 by `setup.sh`).
  If you only export `NVIDIA_API_KEY`, `run_eval.sh` passes it as a CLI flag and warns.
- **Rate limits self-heal.** Gym's model client retries 429/502/503/504 without consuming its retry
  budget, so a throttled run slows down rather than failing.
- **Long rollouts are fine.** No client-side request timeout is set anywhere in the path; a 50-step
  task can take as long as it takes.
- **Teardown reaps orphans.** `gym env start` only cleans up on `SIGINT`, and it kills its `bash -c`
  wrappers rather than the `python app.py` grandchildren, which are then reparented to init and sit
  on their ports for a couple of minutes. `run_eval.sh` starts the servers under job control
  (`set -m`) so `SIGINT` is actually deliverable — a background job in a non-interactive shell
  inherits `SIGINT` ignored, which makes the signal a silent no-op — and sweeps the leftover
  process group afterwards. Back-to-back runs would otherwise race each other for ports.
- **`prepare.py` does not forward `vf_env_args`.** It calls `create_dataset.py` without
  `--env-args`, so the materialized row set comes from the AutomationBench package defaults rather
  than the `domains: all, toolset: api` in `config.yaml`. They agree today — the default is exactly
  the 600 scored tasks — and `setup.sh` checks the count in case that stops being true.
