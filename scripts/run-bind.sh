#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# The app build copies the AI sidecar only if it already exists, and chat can't connect without it.
if [[ ! -f backend/dist/bind-backend ]]; then
  if ! command -v bun >/dev/null 2>&1; then
    echo "error: Bun is not installed. Bind needs it to build the AI sidecar that chat runs on." >&2
    echo "Install Bun 1.3.x (https://bun.sh), then run this script again." >&2
    exit 1
  fi
  echo "==> Building the AI sidecar (backend/dist/bind-backend)"
  (cd backend && bun install --frozen-lockfile && bun run build)
fi

# The project names the maintainer's Apple team. These two settings sign the build to run
# locally instead, so it works on any Mac.
xcodebuild \
  -project Bind.xcodeproj \
  -scheme Bind \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath .build/DerivedData \
  CODE_SIGN_IDENTITY=- \
  DEVELOPMENT_TEAM= \
  build

open "$ROOT/.build/DerivedData/Build/Products/Debug/Bind.app"
