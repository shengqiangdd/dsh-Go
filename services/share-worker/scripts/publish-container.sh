#!/usr/bin/env bash
# Publishes a manual container update feed (docs/design/container-update.md)
# to the public download bucket:
#
#   container/<abi>/<base|engine archive>  immutable, versioned names
#   container/<abi>/SHA256SUMS
#   container/<abi>/update.json
#
# Same credentials, bucket, dry-run and verification flags as publish-engine.sh:
#
#   CF_TOKEN_FILE=<file> scripts/publish-container.sh ../../container [--dry-run] [--skip-verify]
set -euo pipefail
exec "$(dirname "$0")/publish-engine.sh" "$@" --kind container
