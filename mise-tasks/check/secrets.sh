#!/usr/bin/env bash
# MISE description="Scan repository or staged changes for secrets with gitleaks"
# USAGE flag "--staged" help="Scan staged changes only (pre-commit mode)"
set -euo pipefail
args=(git --redact --verbose)
if [[ "${usage_staged:-false}" == "true" ]]; then
  args+=(--pre-commit --staged)
fi
exec gitleaks ${args[@]+"${args[@]}"}
