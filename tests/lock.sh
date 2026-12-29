#!/usr/bin/env bash
# Proves that a command wrapped by wrapCommand really cannot write to a locked repo.
set -u

core="$(cd "$(dirname "$0")/.." && pwd)/claude/hooks/core.ts"

if [ -x /usr/bin/sandbox-exec ] && /usr/bin/sandbox-exec -p '(version 1)(allow default)' /usr/bin/true 2>/dev/null; then
  kind=sandbox-exec
elif bwrap --dev-bind / / true 2>/dev/null; then
  kind=bwrap
else
  echo 'skip: no working sandbox-exec or bwrap'
  exit 0
fi

tmp=$(cd "$(mktemp -d)" && pwd -P) || exit 1
trap 'rm -rf "$tmp"' EXIT
repo=$tmp/repo wt=$tmp/wt state=$tmp/state out=$tmp/out link=$tmp/link
mkdir "$repo" "$state" "$out"

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
git init -q "$repo"
echo one > "$repo/file"
git -C "$repo" add file && git -C "$repo" commit -qm one
git -C "$repo" worktree add -q "$wt" -b side
echo two >> "$repo/file"
ln -s "$repo" "$link"
echo log > "$state/user.jsonl"

# wrap CWD COMMAND: the locked form of COMMAND, the main repo being under review
wrap() {
  node --experimental-strip-types --no-warnings --input-type=module -e '
    const { pathToFileURL } = await import("node:url")
    const [core, kind, repo, stateDir, cwd, command] = process.argv.slice(1)
    const { wrapCommand } = await import(pathToFileURL(core))
    const roots = [{ path: repo, gitdir: `${repo}/.git`, common: `${repo}/.git` }]
    process.stdout.write(wrapCommand(command, { roots, stateDir, cwd }, kind))
  ' -- "$core" "$kind" "$repo" "$state" "$1" "$2"
}
# run DIR LOCK_CWD COMMAND
run() {
  local wrapped
  wrapped=$(wrap "$2" "$3") || { echo 'FAIL cannot wrap' >&2; exit 1; }
  (cd "$1" && bash -c "$wrapped" 2>&1)
}
snapshot() {
  find "$repo" "$state" -print | LC_ALL=C sort
  find "$repo" "$state" -type f -exec cksum {} + | LC_ALL=C sort
}

failed=0
report() { # STATUS NAME [DETAIL]
  if [ "$1" = 0 ]; then echo "ok   $2"; else
    echo "FAIL $2${3:+: $3}"
    failed=1
  fi
}
# denied NAME COMMAND [DIR]: the command fails and nothing changes
denied() {
  local before output status
  before=$(snapshot)
  output=$(run "${3:-$repo}" "$repo" "$2")
  status=$?
  [ $status != 0 ] && [ "$before" = "$(snapshot)" ]
  report $? "denied: $1" "exit $status, $output"
}
# allowed NAME COMMAND EXPECTED [DIR]: the command succeeds and prints EXPECTED
allowed() {
  local output status
  output=$(run "${4:-$repo}" "$repo" "$2")
  status=$?
  [ $status = 0 ] && [[ $output == *"$3"* ]]
  report $? "allowed: $1" "exit $status, $output"
}

denied 'echo > file' 'echo x > file'
denied 'python3 write' "python3 -c 'open(\"file\", \"w\").write(\"x\")'"
denied 'git commit' 'git commit -am x'
denied 'git add' 'git add file'
denied 'rm' 'rm -f file'
denied 'mv' 'mv file moved'
denied 'write through symlink' "echo x > '$link/file'" "$out"
denied 'sed -i' 'sed -i.bak s/one/x/ file'
denied 'write to state dir' "echo x >> '$state/user.jsonl'"

allowed 'git status' 'git status --short' ' M file'
allowed 'git diff' 'git diff' '+two'
allowed 'cat' 'cat file' one
allowed 'write outside' "echo hi > '$out/f' && cat '$out/f'" hi

echo near > "$wt/near"
git -C "$wt" add near
head=$(git -C "$wt" rev-parse HEAD)
run "$wt" "$repo/sub" 'git commit -qm near' >/dev/null
status=$?
[ $status != 0 ] && [ "$(git -C "$wt" rev-parse HEAD)" = "$head" ]
report $? 'related cwd cannot commit in linked worktree' "exit $status"

output=$(run "$wt" "$wt" 'git commit -qm far')
status=$?
[ $status = 0 ] && [ "$(git -C "$wt" log -1 --format=%s)" = far ]
report $? 'unrelated cwd can commit in linked worktree' "exit $status, $output"

before=$(snapshot)
run "$wt" "$wt" "echo x > '$repo/file'" >/dev/null
[ $? != 0 ] && [ "$before" = "$(snapshot)" ]
report $? 'unrelated cwd still cannot write the reviewed files'

# The other way round: the linked worktree is under review.
# wrap_wt CWD COMMAND
wrap_wt() {
  node --experimental-strip-types --no-warnings --input-type=module -e '
    const { pathToFileURL } = await import("node:url")
    const [core, kind, wt, repo, stateDir, cwd, command] = process.argv.slice(1)
    const { wrapCommand } = await import(pathToFileURL(core))
    const roots = [{ path: wt, gitdir: `${repo}/.git/worktrees/wt`, common: `${repo}/.git` }]
    process.stdout.write(wrapCommand(command, { roots, stateDir, cwd }, kind))
  ' -- "$core" "$kind" "$wt" "$repo" "$state" "$1" "$2"
}
# run_wt CWD COMMAND: the command runs in CWD, which is also the session's
run_wt() {
  local wrapped
  wrapped=$(wrap_wt "$1" "$2") || { echo 'FAIL cannot wrap' >&2; exit 1; }
  (cd "$1" && bash -c "$wrapped" 2>&1)
}
everything() {
  find "$repo" "$wt" "$state" -print | LC_ALL=C sort
  find "$repo" "$wt" "$state" -type f -exec cksum {} + | LC_ALL=C sort
}
# denied_wt NAME CWD COMMAND
denied_wt() {
  local before output status
  before=$(everything)
  output=$(run_wt "$2" "$3")
  status=$?
  [ $status != 0 ] && [ "$before" = "$(everything)" ]
  report $? "denied: $1" "exit $status, $output"
}

gitdir=$repo/.git/worktrees/wt
branch=$(git -C "$wt" symbolic-ref HEAD)
mkdir -p "$repo/.git/hooks"

denied_wt 'worktree review, related cwd: branch ref' "$wt" "echo x > '$repo/.git/$branch'"
denied_wt 'worktree review, related cwd: main config' "$wt" "echo x >> '$repo/.git/config'"
denied_wt 'worktree review, related cwd: main hooks' "$wt" "echo x > '$repo/.git/hooks/x'"
denied_wt 'worktree review, unrelated cwd: reviewed files' "$repo" "echo x > '$wt/file'"
denied_wt 'worktree review, unrelated cwd: its gitdir' "$repo" "echo x > '$gitdir/x'"
denied_wt 'worktree review, unrelated cwd: its index' "$repo" "echo x >> '$gitdir/index'"

head=$(git -C "$repo" rev-parse HEAD)
output=$(run_wt "$repo" 'git commit -qam main')
status=$?
[ $status = 0 ] && [ "$(git -C "$repo" rev-parse HEAD)" != "$head" ]
report $? 'worktree review, unrelated cwd can commit in the main checkout' "exit $status, $output"

# quoting NAME COMMAND EXPECTED: the output is exactly EXPECTED
quoting() {
  local output
  output=$(run "$repo" "$repo" "$2")
  [ "$output" = "$3" ]
  report $? "quoting: $1" "got $output"
}
quoting 'single quotes' "echo 'a  b' 'it'\\''s'" "a  b it's"
quoting 'double quotes' 'echo "a  b" "say \"hi\""' 'a  b say "hi"'
quoting '$VARS' 'x="v  w"; echo "$x" '\''$x'\'' $((1+2))' 'v  w $x 3'
quoting 'newlines' $'echo one\necho \'two\nthree\'' $'one\ntwo\nthree'

exit $failed
