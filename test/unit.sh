#!/usr/bin/env bash
# The run inputs below are single-quoted on purpose: the action expands them.
# shellcheck disable=SC2016
#
# Tests of scripts/rystic-action.sh that need no license, no Docker and no
# network: input checks, the license's shape, the app's wait and the test
# command's exit status.
#   test/unit.sh
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/scripts/rystic-action.sh
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"; [ -z "${SERVER_PID:-}" ] || kill "$SERVER_PID" 2>/dev/null' EXIT

FAKE_LICENSE='{"payload":"eyJsaWNlbnNlZSI6InRlc3QifQ","signature":"c2lnbmF0dXJlLXNlY3JldA"}'
FAKE_LICENSE_B64=$(printf '%s' "$FAKE_LICENSE" | base64 | tr -d '\n')
touch "$WORK/rystic.yaml" "$WORK/compose.yaml"

failures=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1"; failures=$((failures + 1)); }

# run_case NAME VAR=VALUE...: runs one subcommand ($SUB, default check) with
# only the given inputs, in a fresh state directory, or in the one $STATE_OF
# names; sets $out and $rc.
run_case() {
  local name=$1
  shift
  local state=$WORK/state-${STATE_OF:-$name}
  [ -n "${STATE_OF:-}" ] || rm -rf "$state"
  out=$(env -i PATH="$PATH" HOME="$HOME" RUNNER_TEMP="$WORK" RYSTIC_ACTION_STATE="$state" \
    INPUT_WORKING_DIRECTORY="$WORK" INPUT_RUN='true' INPUT_STRICT=false INPUT_WAIT_TIMEOUT=5 \
    "$@" bash "$SCRIPT" "${SUB:-check}" 2>&1)
  rc=$?
}

# expect_fail NAME SUBSTRING VAR=VALUE...: the case exits non-zero and says SUBSTRING.
expect_fail() {
  local name=$1 want=$2
  shift 2
  run_case "$name" "$@"
  if [ "$rc" = 0 ]; then
    fail "$name: exited 0, want a failure saying: $want"
  elif ! grep -qF -- "$want" <<<"$out"; then
    fail "$name: exit $rc without \"$want\" in: $out"
  else
    pass "$name"
  fi
}

# expect_ok NAME VAR=VALUE...: the case exits 0.
expect_ok() {
  local name=$1
  shift
  run_case "$name" "$@"
  if [ "$rc" = 0 ]; then pass "$name"; else fail "$name: exit $rc: $out"; fi
}

# assert NAME CMD...: passes when CMD succeeds.
assert() {
  local name=$1
  shift
  if "$@"; then pass "$name"; else fail "$name: exit $rc: $out"; fi
}

# never_echoes NAME SECRET: the last case's output carries SECRET nowhere but a mask command.
never_echoes() {
  if grep -v '^::add-mask::' <<<"$out" | grep -qF -- "$2"; then fail "$1: printed the license"; else pass "$1: license not printed"; fi
}

STACK=INPUT_STACK_FILE=rystic.yaml
COMPOSE=INPUT_COMPOSE_FILE=compose.yaml

# --- the license ---------------------------------------------------------------
expect_fail missing-license 'the license input is empty' "$STACK"
expect_fail missing-license-names-forks 'forks' "$STACK"
expect_fail api-key 'an API key' "$STACK" INPUT_LICENSE=rys_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG
expect_fail garbage-license 'is not a Rystic license' "$STACK" INPUT_LICENSE='hunter2-not-a-license'
never_echoes garbage-license hunter2-not-a-license
expect_fail json-without-signature 'is not a Rystic license' "$STACK" INPUT_LICENSE='{"payload":"x-secret-payload"}'
never_echoes json-without-signature x-secret-payload
expect_fail two-json-documents 'is not a Rystic license' "$STACK" INPUT_LICENSE="$FAKE_LICENSE $FAKE_LICENSE"
expect_ok json-license "$STACK" INPUT_LICENSE="$FAKE_LICENSE"
assert "json-license: masked" grep -qF "::add-mask::$FAKE_LICENSE" <<<"$out"
expect_ok pretty-json-license "$STACK" INPUT_LICENSE="$(jq . <<<"$FAKE_LICENSE")"
assert "pretty-json-license: compact form masked" grep -qF "::add-mask::$FAKE_LICENSE" <<<"$out"
expect_ok base64-license "$STACK" INPUT_LICENSE="$FAKE_LICENSE_B64"
assert "base64-license: decoded form masked" grep -qF "::add-mask::$FAKE_LICENSE" <<<"$out"

# --- the stack -----------------------------------------------------------------
L=INPUT_LICENSE=$FAKE_LICENSE
expect_fail no-stack 'set stack-file or compose-file' "$L"
expect_fail both-stacks 'set stack-file or compose-file, not both' "$L" "$STACK" "$COMPOSE"
expect_fail stack-file-missing 'stack-file nope.yaml: no such file' "$L" INPUT_STACK_FILE=nope.yaml
expect_fail compose-file-missing 'compose-file nope.yaml: no such file' "$L" INPUT_COMPOSE_FILE=nope.yaml
expect_fail working-directory-missing 'working-directory' "$L" "$STACK" INPUT_WORKING_DIRECTORY="$WORK/nope"
expect_ok compose-only "$L" "$COMPOSE"
assert "compose-only: saves the compose mode" grep -qx compose "$WORK/state-compose-only/vars/mode"
expect_ok stack-only "$L" "$STACK"
assert "stack-only: saves the stack mode" grep -qx stack "$WORK/state-stack-only/vars/mode"

# --- the other inputs ------------------------------------------------------------
expect_fail run-empty 'the run input is empty' "$L" "$STACK" INPUT_RUN=
expect_fail strict-not-boolean 'strict must be true or false' "$L" "$STACK" INPUT_STRICT=yes
expect_fail strict-with-compose 'strict applies to a stack-file' "$L" "$COMPOSE" INPUT_STRICT=true
expect_fail wait-for-not-url 'wait-for must be an http:// or https:// URL' "$L" "$STACK" INPUT_WAIT_FOR=localhost:3000
expect_fail wait-timeout-not-number 'wait-timeout must be a whole number of seconds' "$L" "$STACK" INPUT_WAIT_TIMEOUT=2m
expect_fail rystic-version-not-version 'rystic-version must be a version' "$L" "$STACK" INPUT_RYSTIC_VERSION='v1; rm -rf /'
expect_fail logs-name-slash 'logs-name' "$L" "$STACK" INPUT_LOGS_NAME=a/b
expect_ok strict-with-stack "$L" "$STACK" INPUT_STRICT=true

# --- the app's wait ---------------------------------------------------------------
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
PORT=$(free_port)
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$WORK" >/dev/null 2>&1 &
SERVER_PID=$!
SUB='wait' expect_ok wait-for-live INPUT_WAIT_FOR="http://127.0.0.1:$PORT/"
CLOSED=$(free_port)
SUB='wait' expect_fail wait-for-timeout "http://127.0.0.1:$CLOSED/ did not answer within 2 s" INPUT_WAIT_FOR="http://127.0.0.1:$CLOSED/" INPUT_WAIT_TIMEOUT=2
SUB='wait' expect_ok wait-for-unset

# The app starts in the background; one that exits early fails the wait at once.
SUB='start' expect_fail app-exits-early 'the app exited with status 7 before' INPUT_START='echo starting; exit 7' \
  INPUT_WAIT_FOR="http://127.0.0.1:$CLOSED/" INPUT_WAIT_TIMEOUT=30
assert "app-exits-early: shows the app's output" grep -qF 'starting' <<<"$out"

# --- the test command ---------------------------------------------------------------
SUB='test' expect_ok run-passes INPUT_RUN='test "$PWD" = "$WORK_DIR"' WORK_DIR="$WORK"
SUB='test' run_case run-fails INPUT_RUN='echo failing; exit 3'
assert "run-fails: exit status is the test's" [ "$rc" = 3 ]
SUB='test' run_case run-hides-license INPUT_RUN='[ -z "${RYSTIC_LICENSE:-}" ]' RYSTIC_LICENSE=x
assert "run-hides-license: the test command gets no RYSTIC_LICENSE" [ "$rc" = 0 ]
SUB='test' run_case run-hides-login INPUT_RUN='echo "config=${DOCKER_CONFIG:-unset}"'
assert "run-hides-login: the test command gets the runner's Docker config, not the login's" grep -qx 'config=unset' <<<"$out"

# The later steps get no inputs but the license: they read what check saved.
expect_ok check-saves "$L" "$STACK" INPUT_RUN='echo "saved-run in $PWD"; exit 4'
STATE_OF=check-saves SUB='test' run_case saved-run INPUT_RUN= INPUT_WORKING_DIRECTORY=/
assert "saved-run: test runs check's run input" [ "$rc" = 4 ]
assert "saved-run: in check's working-directory" grep -qF "saved-run in $WORK" <<<"$out"

echo
if [ "$failures" -gt 0 ]; then
  echo "$failures failed"
  exit 1
fi
echo "all passed"
