#!/usr/bin/env bash
# MISE description="Run all local static checks, linters, and task unit tests"
# MISE depends_post=[
# MISE   "check:compliance",
# MISE   "check:arch",
# MISE   "check:tests",
# MISE   "check:lang",
# MISE   "check:formal",
# MISE   "lint:actions",
# MISE   "lint:shell",
# MISE   "lint:swift",
# MISE   "lint:python",
# MISE   "lint:dprint",
# MISE   "test:tasks",
# MISE ]
set -euo pipefail
exec mise tasks validate
