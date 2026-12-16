#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

APP="$ROOT/dist/SkyDiveClone.app"
NEED_BUILD=0
if [ ! -x "$APP/Contents/MacOS/SkyDiveClone" ]; then
    NEED_BUILD=1
elif [ -n "$(find Package.swift Sources Resources -type f -newer "$APP/Contents/MacOS/SkyDiveClone" -print -quit 2>/dev/null)" ]; then
    NEED_BUILD=1
fi
if [ "$NEED_BUILD" = "1" ]; then
    "$ROOT/scripts/build-app.sh"
fi

# An explicit launch override must win even if .env enables all displays.
launch_multi_display="${SKYDIVE_MULTI_DISPLAY:-}"
if [ -f "$ROOT/.env" ]; then
    set -a
    # shellcheck disable=SC1091
    source "$ROOT/.env"
    set +a
fi
if [ -n "$launch_multi_display" ]; then
    SKYDIVE_MULTI_DISPLAY="$launch_multi_display"
fi

if [ -z "${OPENAI_API_KEY:-}" ]; then
    echo "OPENAI_API_KEY is not set. Put it in $ROOT/.env first." >&2
    exit 1
fi

ENV_ARGS=(--env "SKYDIVE_ENV_FILE=$ROOT/.env" --env "OPENAI_API_KEY=$OPENAI_API_KEY")
for name in SKYDIVE_MODEL SKYDIVE_REASONING SKYDIVE_MAX_STEPS SKYDIVE_IMAGE_MAX_WIDTH \
            SKYDIVE_JPEG_QUALITY SKYDIVE_ACTION_SPEED SKYDIVE_TRANSCRIBE_MODEL \
            SKYDIVE_SPEAK SKYDIVE_PROXY HTTPS_PROXY https_proxy \
            SKYDIVE_VOICE_MODE SKYDIVE_REALTIME_MODEL SKYDIVE_STREAM_CAPTURE SKYDIVE_MULTI_DISPLAY \
            SKYDIVE_BASE_URL OPENAI_BASE_URL SKYDIVE_DEBUG SKYDIVE_SIGN_IDENTITY; do
    value="${!name:-}"
    if [ -n "$value" ]; then
        ENV_ARGS+=(--env "$name=$value")
    fi
done

exec open -n "$APP" "${ENV_ARGS[@]}" --args "$@"
