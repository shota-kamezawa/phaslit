#!/usr/bin/env bash
# MISE description="Verify CPhaslitAtomics weak memory model safety with GenMC in Podman"
# MISE depends=["build:atomics-genmc"]
set -euo pipefail
exec podman run --rm --platform linux/amd64 phaslit-genmc
