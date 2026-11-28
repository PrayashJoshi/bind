#!/usr/bin/env bash
# Compile the Bind sidecar into a self-contained Mach-O executable with `bun build --compile`.
#
# Standalone, compiled Mach-O binary speaking JSON-RPC 2.0 over stdio,
# completely isolated from ~/.pi/.
#
#   BIND_UNIVERSAL=1   build x86_64 + arm64 and lipo them
#   default            arm64 only (local macOS arm64 development)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

BUN="${BUN:-$(command -v bun || true)}"
if [[ -z "$BUN" ]]; then
    echo "error: bun not found. Install from https://bun.sh (the sidecar is compiled with it)." >&2
    exit 1
fi

mkdir -p dist
entry="src/main.ts"
# A compiled binary otherwise reads bunfig.toml and .env from its working directory.
# --minify keeps cold start within budget now that pi's harness is bundled; --bytecode is
# faster still, but makes the binary 142 MB.
build_flags=(--minify --no-compile-autoload-bunfig --no-compile-autoload-dotenv)

if [[ "${BIND_UNIVERSAL:-0}" == "1" ]]; then
    echo "==> Building universal (x86_64 + arm64)"
    tmp="$(mktemp -d)"
    "$BUN" build "$entry" --compile "${build_flags[@]}" --target=bun-darwin-arm64 --outfile="$tmp/arm64"
    "$BUN" build "$entry" --compile "${build_flags[@]}" --target=bun-darwin-x64   --outfile="$tmp/x64"
    lipo -create "$tmp/arm64" "$tmp/x64" -output dist/bind-backend
    rm -rf "$tmp"
else
    ARCH="$(uname -m)"
    if [[ "$ARCH" == "arm64" ]]; then
        TARGET="bun-darwin-arm64"
    else
        TARGET="bun-darwin-x64"
    fi
    echo "==> Building $ARCH standalone binary with bun build --compile ($TARGET)"
    "$BUN" build "$entry" --compile "${build_flags[@]}" --target="$TARGET" --outfile=dist/bind-backend
fi

chmod +x dist/bind-backend
lipo -info dist/bind-backend 2>/dev/null || true
echo "==> $(cd dist && pwd)/bind-backend"
