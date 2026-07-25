#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-run}"
APP_NAME="${FREEFLOW_APP_NAME:-FreeFlow Dev}"
BUNDLE_ID="${FREEFLOW_BUNDLE_ID:-com.zachlatta.freeflow.dev}"
SIGNING_IDENTITY="${FREEFLOW_CODESIGN_IDENTITY:--}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="$ROOT_DIR/build/$APP_NAME.app"
APP_BINARY="$APP_BUNDLE/Contents/MacOS/$APP_NAME"

usage() {
    echo "usage: $0 [run|--build|--test|--debug|--logs|--telemetry|--verify]" >&2
}

select_xcode() {
    local candidate="${DEVELOPER_DIR:-}"

    if [[ -n "$candidate" && -x "$candidate/usr/bin/xcodebuild" ]]; then
        export DEVELOPER_DIR="$candidate"
        return
    fi

    candidate="$(xcode-select -p 2>/dev/null || true)"
    if [[ -n "$candidate" && -x "$candidate/usr/bin/xcodebuild" ]]; then
        export DEVELOPER_DIR="$candidate"
        return
    fi

    candidate="/Applications/Xcode.app/Contents/Developer"
    if [[ -x "$candidate/usr/bin/xcodebuild" ]]; then
        export DEVELOPER_DIR="$candidate"
        return
    fi

    echo "error: full Xcode is required. Install Xcode or set DEVELOPER_DIR to an Xcode Contents/Developer directory." >&2
    exit 1
}

case "$MODE" in
    run|--build|build|--test|test|--debug|debug|--logs|logs|--telemetry|telemetry|--verify|verify)
        ;;
    *)
        usage
        exit 2
        ;;
esac

select_xcode

echo "Using DEVELOPER_DIR=$DEVELOPER_DIR"

if [[ "$MODE" == "--test" || "$MODE" == "test" ]]; then
    make -C "$ROOT_DIR" test
    exit 0
fi

make -C "$ROOT_DIR" all \
    APP_NAME="$APP_NAME" \
    BUNDLE_ID="$BUNDLE_ID" \
    CODESIGN_IDENTITY="$SIGNING_IDENTITY"

if [[ "$MODE" == "--build" || "$MODE" == "build" ]]; then
    exit 0
fi

pkill -x "$APP_NAME" >/dev/null 2>&1 || true

open_app() {
    /usr/bin/open -n "$APP_BUNDLE"
}

case "$MODE" in
    run)
        open_app
        ;;
    --debug|debug)
        lldb -- "$APP_BINARY"
        ;;
    --logs|logs)
        open_app
        /usr/bin/log stream --info --style compact --predicate "process == \"$APP_NAME\""
        ;;
    --telemetry|telemetry)
        open_app
        /usr/bin/log stream --info --style compact --predicate "subsystem == \"$BUNDLE_ID\""
        ;;
    --verify|verify)
        open_app
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            if pgrep -x "$APP_NAME" >/dev/null; then
                echo "Verified $APP_NAME is running"
                exit 0
            fi
            sleep 0.5
        done
        echo "error: $APP_NAME did not remain running after launch" >&2
        exit 1
        ;;
esac
