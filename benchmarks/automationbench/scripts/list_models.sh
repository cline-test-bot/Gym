#!/usr/bin/env bash
# List the models the NVIDIA inference gateway serves for your key.
#
# The catalog at https://inference.nvidia.com is a browser UI; this queries its
# OpenAI-compatible API (https://inference-api.nvidia.com/v1/models by default).
#
# Usage:
#   ./benchmarks/automationbench/scripts/list_models.sh [pattern] [--json]
#
# Examples:
#   ./benchmarks/automationbench/scripts/list_models.sh              # every model id
#   ./benchmarks/automationbench/scripts/list_models.sh gpt          # ids matching /gpt/i
#   ./benchmarks/automationbench/scripts/list_models.sh '' --json    # raw API response

# shellcheck source=_common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"

require_cmd curl
require_cmd jq

PATTERN=""
AS_JSON=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --json)    AS_JSON=true ;;
        -h|--help) sed -n '2,14p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *)         PATTERN="$1" ;;
    esac
    shift
done

BASE_URL="$(ab_base_url)"
KEY="$(ab_require_api_key)"

RESPONSE="$(curl -sS --max-time 60 -H "Authorization: Bearer ${KEY}" "${BASE_URL}/models")" \
    || die "Request to ${BASE_URL}/models failed."

if ! jq -e '.data' >/dev/null 2>&1 <<<"$RESPONSE"; then
    die "Unexpected response from ${BASE_URL}/models: $(head -c 300 <<<"$RESPONSE")"
fi

if $AS_JSON; then
    jq . <<<"$RESPONSE"
    exit 0
fi

jq -r --arg pattern "$PATTERN" \
    '.data[].id | select($pattern == "" or (ascii_downcase | contains($pattern | ascii_downcase)))' \
    <<<"$RESPONSE" | sort

COUNT="$(jq -r --arg pattern "$PATTERN" \
    '[.data[].id | select($pattern == "" or (ascii_downcase | contains($pattern | ascii_downcase)))] | length' \
    <<<"$RESPONSE")"
log "${COUNT} model(s)${PATTERN:+ matching \"$PATTERN\"} at ${BASE_URL}"
