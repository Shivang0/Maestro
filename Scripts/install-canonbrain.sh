#!/usr/bin/env bash
# Bootstraps ~/CanonBrain/ from the repo's bundled defaults. Idempotent.
set -euo pipefail

ROOT="$( cd "$( dirname "${BASH_SOURCE[0]}" )/.." && pwd )"
DEST="$HOME/CanonBrain"

mkdir -p "$DEST"/{Observations,Profile,Canon,.audit}

for canon in "$ROOT/CanonBrain/Canon/"*.md; do
    cp -n "$canon" "$DEST/Canon/$(basename "$canon")"
done

if [[ ! -f "$DEST/Profile/persona.md" ]]; then
    cp "$ROOT/CanonBrain/Profile/persona.md" "$DEST/Profile/persona.md"
fi

cp -n "$ROOT/Resources/replay.json" "$DEST/replay.json" 2>/dev/null || true

if [[ ! -f "$DEST/.env" && -f "$ROOT/.env" ]]; then
    cp "$ROOT/.env" "$DEST/.env"
fi

echo "CanonBrain installed at $DEST"
ls -la "$DEST"
