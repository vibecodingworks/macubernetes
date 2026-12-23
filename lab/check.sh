#!/bin/bash
# Build the local-only fixtures and engine in a private, short-lived workspace.
set -euo pipefail
cd "$(dirname "$0")"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/kh-check.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
go build -o "$scratch/kube-lab" .
go build -tags streamtest -o "$scratch/stream-lab" .
(
    cd ../engine
    go build -o "$scratch/kube-engine" .
    KH_LAB_BIN="$scratch/kube-lab" KH_STREAM_LAB_BIN="$scratch/stream-lab" \
        go test -count=1 -v -timeout=90s .
)
KH_ENGINE="$scratch/kube-engine" go test -count=1 -v -timeout=220s .
