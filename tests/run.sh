#!/usr/bin/env bash
# Runs every suite at once and prints each one's output. Fails if any fails.
set -u

cd "$(dirname "$0")/.." || exit 1
logs=$(mktemp -d) || exit 1
trap 'rm -rf "$logs"' EXIT

tests/gen_fixtures.sh || exit 1

names=() pids=()
start() { # NAME COMMAND...
  local name=$1
  shift
  "$@" >"$logs/$name" 2>&1 </dev/null &
  names+=("$name") pids+=($!)
}

start lua nvim --headless -u NONE -l tests/run.lua
if command -v claude >/dev/null; then
  start claude claude plugin test claude
else
  echo 'skip: claude is not on PATH, so the plugin tests do not run'
fi
start lock bash tests/lock.sh

failed=()
for i in "${!names[@]}"; do
  wait "${pids[$i]}" || failed+=("${names[$i]}")
  printf '\n=== %s ===\n' "${names[$i]}"
  cat "$logs/${names[$i]}"
done

if [ ${#failed[@]} -gt 0 ]; then
  printf '\nfailed: %s\n' "${failed[*]}"
  exit 1
fi
printf '\nall passed\n'
