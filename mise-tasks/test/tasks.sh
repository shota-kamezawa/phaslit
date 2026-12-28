#!/usr/bin/env bash
# MISE description="Run unit tests for Python development tasks"
# MISE env={PYTHONDONTWRITEBYTECODE = "1"}
set -euo pipefail
exec python3 -m unittest discover -s mise-tasks/_tests -t mise-tasks/_tests -v
