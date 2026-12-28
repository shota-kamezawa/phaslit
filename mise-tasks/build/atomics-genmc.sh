#!/usr/bin/env bash
# MISE description="Build the GenMC verification container image with Podman"
set -euo pipefail
exec podman build \
  --platform linux/amd64 \
  --ignorefile specs/genmc/Dockerfile.dockerignore \
  -f specs/genmc/Dockerfile \
  -t phaslit-genmc \
  .
