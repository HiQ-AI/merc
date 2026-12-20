#!/bin/bash
# These negative tests exit before state creation or any iTerm2 AppleEvent.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
home=$(mktemp -d "${TMPDIR:-/tmp}/merc-arguments.XXXXXX")
trap 'rm -rf -- "$home"' EXIT
count=0
reject() {
  local expected='reserved Claude mode/name argument' output status
  case "$*" in
    *--resume*|*--continue*|*--session-id*|*--fork-session*|-r*|-c|-c\ *) expected='reserved Claude session argument' ;;
  esac
  set +e
  output=$(HOME="$home" "$root/merc" open argument-test . -- "$@" 2>&1)
  status=$?
  set -e
  [[ $status -ne 0 ]] || { printf 'Unexpectedly accepted reserved arguments\n' >&2; exit 1; }
  [[ "$output" == *"$expected"* ]] || { printf 'Wrong rejection: %s\n' "$output" >&2; exit 1; }
  [[ ! -e "$home/.local/state/merc" ]] || { printf 'Rejection created state\n' >&2; exit 1; }
  count=$((count + 1))
}
reject -p
reject --print
reject --print=true
reject -phello
reject -cp
reject -vphello
reject --bg
reject --bg=true
reject --background
reject --background=true
reject -n other
reject -nother
reject -vnother
reject -cnother
reject --name other
reject --name=other
# Allowed flags do not shield a later reserved flag.
reject --permission-mode bypassPermissions --name=other
reject --model opus --bg
# Session selection belongs to merc (open assigns, resume reuses).
reject -r
reject -r 0b6d3c1e-0000-4000-8000-000000000000
reject -c
reject --resume
reject --resume=x
reject --continue
reject --session-id 0b6d3c1e-0000-4000-8000-000000000000
reject --fork-session
# resume refuses before any iTerm2 AppleEvent when nothing identifies a session.
fails() {
  local want=$1 output status; shift
  set +e; output=$(HOME="$home" "$root/merc" "$@" 2>&1); status=$?; set -e
  [[ $status -ne 0 && "$output" == *"$want"* ]] || { printf 'Unexpected resume result: %s\n' "$output" >&2; exit 1; }
  count=$((count + 1))
}
fails 'no Claude session recorded' resume nothing-recorded .
fails 'no transcript for session' resume no-transcript 0b6d3c1e-0000-4000-8000-000000000000 .
fails 'reserved Claude session argument' resume reserved 0b6d3c1e-0000-4000-8000-000000000000 . -- --continue
# Controller ownership is a leading option and invalid IDs fail before state creation.
for invalid_owner in '' '-bad' 'bad/id' 'bad space' 'bad;value'; do
  set +e
  output=$(HOME="$home" "$root/merc" --owner "$invalid_owner" list 2>&1)
  status=$?
  set -e
  [[ $status -ne 0 && "$output" == *'owner'* ]] || { printf 'Invalid owner accepted: %s\n' "$invalid_owner" >&2; exit 1; }
done
count=$((count + 5))
printf '%s argument and owner tests passed; no sessions created\n' "$count"
