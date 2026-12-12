#!/bin/bash
# ci.sh — run all deterministic checks against the codebase.
#
# Usage:
#   ./scripts/ci.sh          # check only (CI mode)
#   ./scripts/ci.sh --fix    # auto-format Swift files, then run all checks
#   ./scripts/ci.sh --lint   # only format, lint, strict build, shell & asset checks
#   ./scripts/ci.sh --test   # only unit tests and CLI smoke tests
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

MODE="all"
FIX=false

for arg in "$@"; do
  case "$arg" in
    --fix)  FIX=true ;;
    --lint) MODE="lint" ;;
    --test) MODE="test" ;;
    -h|--help)
      sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

SWIFT_FILES=(oncall-light.swift tests/main.swift)
SHELL_FILES=(install.sh scripts/ci.sh)

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

step() {
  printf '\n\033[1;34m==> %s\033[0m\n' "$1"
}

run_lint() {
  step "Swift format"
  if ! swift format --version >/dev/null 2>&1; then
    echo "swift format not found (requires Swift 6+ / Xcode Command Line Tools)." >&2
    exit 1
  fi

  if [ "$FIX" = true ]; then
    swift format format --configuration .swift-format --in-place "${SWIFT_FILES[@]}"
    echo "Formatted ${SWIFT_FILES[*]}"
  else
    local format_failed=0
    for f in "${SWIFT_FILES[@]}"; do
      if ! diff -u "$f" <(swift format format --configuration .swift-format "$f"); then
        format_failed=1
      fi
    done
    if [ "$format_failed" -ne 0 ]; then
      echo "Swift formatting issues found. Run ./scripts/ci.sh --fix" >&2
      exit 1
    fi
    echo "Format check passed."
  fi

  step "Swift lint"
  swift format lint --configuration .swift-format --strict "${SWIFT_FILES[@]}"
  echo "Lint check passed."

  step "Strict Swift build"
  swiftc -O -warnings-as-errors -strict-concurrency=complete oncall-light.swift -o "$TMP_DIR/oncall-light"
  echo "Compiled cleanly with -warnings-as-errors -strict-concurrency=complete."

  step "Shell & asset checks"
  for sh_file in "${SHELL_FILES[@]}"; do
    bash -n "$sh_file"
  done
  if command -v shellcheck >/dev/null 2>&1; then
    shellcheck "${SHELL_FILES[@]}"
  fi
  test -f assets/AppIcon.icns
  test -f assets/AppIcon.png
  if [ "$(head -c 4 assets/AppIcon.icns)" != "icns" ]; then
    echo "assets/AppIcon.icns is not a valid ICNS file" >&2
    exit 1
  fi
  echo "Shell syntax and icon assets OK."
}

run_tests() {
  step "Swift unit tests"
  swiftc -D TESTING -warnings-as-errors -strict-concurrency=complete \
    oncall-light.swift tests/main.swift -o "$TMP_DIR/oncall-light-tests"
  "$TMP_DIR/oncall-light-tests"

  step "CLI smoke tests"
  if [ ! -x "$TMP_DIR/oncall-light" ]; then
    swiftc -O -warnings-as-errors oncall-light.swift -o "$TMP_DIR/oncall-light"
  fi

  # 1. Missing Hue env vars must fail with guidance on stderr.
  local stderr_out=""
  if stderr_out="$(env -u HUE_BRIDGE -u HUE_KEY -u HUE_LIGHT "$TMP_DIR/oncall-light" 2>&1)"; then
    echo "Expected non-zero exit when HUE_* env vars are unset" >&2
    exit 1
  fi
  if [[ "$stderr_out" != *"Set HUE_BRIDGE, HUE_KEY and HUE_LIGHT"* ]]; then
    echo "Unexpected stderr for missing env vars: $stderr_out" >&2
    exit 1
  fi
  echo "  [PASS] missing env vars exits non-zero with usage message"

  # 2. --mic mode polls CoreAudio and exits 0 cleanly on SIGINT.
  python3 - "$TMP_DIR/oncall-light" <<'PY'
import signal, subprocess, sys, time

bin_path = sys.argv[1]
proc = subprocess.Popen(
    [bin_path, "--mic"],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
time.sleep(1.0)
proc.send_signal(signal.SIGINT)
stdout, stderr = proc.communicate(timeout=5)
if proc.returncode != 0:
    sys.stderr.write(f"Expected exit code 0 on SIGINT, got {proc.returncode}\nstderr: {stderr}\n")
    sys.exit(1)
if "Watching microphone use" not in stdout:
    sys.stderr.write(f"Missing startup banner in stdout:\n{stdout}\n")
    sys.exit(1)
print("  [PASS] --mic starts, polls CoreAudio, and exits cleanly on SIGINT")
PY
}

if [ "$MODE" = "all" ] || [ "$MODE" = "lint" ]; then
  run_lint
fi
if [ "$MODE" = "all" ] || [ "$MODE" = "test" ]; then
  run_tests
fi

printf '\n\033[1;32m==> ci.sh passed\033[0m\n'
