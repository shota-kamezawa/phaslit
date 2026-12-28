#!/usr/bin/env bash
# MISE description="Check formatting of non-Swift/non-Python files with dprint"
# USAGE flag "--allow-no-files" help="Succeed when no files match"
# USAGE arg "[files]..." help="Target files to check"
set -euo pipefail
args=(check)
if [[ "${usage_allow_no_files:-false}" == "true" ]]; then
  args+=(--allow-no-files)
fi
if [[ -n "${usage_files:-}" ]]; then
  files=()
  eval "files=(${usage_files})"
  args+=(${files[@]+"${files[@]}"})
fi
exec dprint ${args[@]+"${args[@]}"}
