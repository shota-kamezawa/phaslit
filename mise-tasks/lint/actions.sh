#!/usr/bin/env bash
# MISE description="Lint GitHub Actions and Dependabot workflows with arbitre"
# USAGE flag "--online" help="Enable online workflow checks"
# USAGE flag "--online-max-wait <duration>" help="Maximum wait duration for online checks"
set -euo pipefail
args=()
if [[ "${usage_online:-false}" == "true" ]]; then
  args+=(--online)
fi
if [[ -n "${usage_online_max_wait:-}" ]]; then
  args+=("--online-max-wait=${usage_online_max_wait}")
fi
exec arbitre ${args[@]+"${args[@]}"}
