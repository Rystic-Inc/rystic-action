#!/usr/bin/env bash
# The run inputs below are single-quoted on purpose: the action expands them.
# shellcheck disable=SC2016
#
# Tests of scripts/rystic-action.sh that need no license, no Docker and no
# network: input checks, the license's and token's shape, the app's wait and the test
# command's exit status.
#   test/unit.sh
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/scripts/rystic-action.sh
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"; [ -z "${SERVER_PID:-}" ] || kill "$SERVER_PID" 2>/dev/null' EXIT

FAKE_LICENSE='{"payload":"eyJsaWNlbnNlZSI6InRlc3QifQ","signature":"c2lnbmF0dXJlLXNlY3JldA"}'
FAKE_LICENSE_B64=$(printf '%s' "$FAKE_LICENSE" | base64 | tr -d '\n')
FAKE_TOKEN=rys_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG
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
  # One awk: an early exit in a pipe would read as "not printed" under pipefail.
  # ENVIRON, not -v, which would read backslashes in SECRET as escapes.
  if s=$2 awk '!/^::add-mask::/ && index($0, ENVIRON["s"]) { f = 1 } END { exit !f }' <<<"$out"; then
    fail "$1: printed the license"
  else
    pass "$1: license not printed"
  fi
}

# no_short_masks: the last case's output masks nothing shorter than 8
# characters, since a short mask would hide that text everywhere in the log.
no_short_masks() { awk '/^::add-mask::/ && length($0) < length("::add-mask::") + 8 { f = 1 } END { exit f }' <<<"$out"; }

# The helpers above catch what they look for, in a long output too. Each probe
# runs in a subshell, so its own pass or fail never reaches the count.
rc=0
probe() {
  local want=$1 name=$2 got
  shift 2
  got=$("$@")
  if [[ $got == "$want"* ]]; then pass "$name"; else fail "$name: got $got"; fi
}
probe FAIL "never_echoes: catches a leak in a long output" \
  bash -c "$(declare -f pass fail never_echoes); out=\$(printf 'x\nsecret-early\n'; seq 100000); never_echoes p secret-early"
probe FAIL "never_echoes: catches a secret with backslashes" \
  bash -c "$(declare -f pass fail never_echoes); out='pre\\x\\npost'; never_echoes p '\\x\\n'"
probe ok "never_echoes: passes a secret only in a mask" \
  bash -c "$(declare -f pass fail never_echoes); out='::add-mask::hidden-value'; never_echoes p hidden-value"
probe ok "no_short_masks: passes long masks" \
  bash -c "$(declare -f no_short_masks); out=\$(for i in \$(seq 100000); do echo '::add-mask::long-enough'; done); no_short_masks && echo ok"
probe exit1 "no_short_masks: catches a 7-character mask" \
  bash -c "$(declare -f no_short_masks); out='::add-mask::1234567'; no_short_masks; echo exit\$?"
probe exit0 "no_short_masks: passes an 8-character mask" \
  bash -c "$(declare -f no_short_masks); out='::add-mask::12345678'; no_short_masks; echo exit\$?"
probe exit1 "no_short_masks: catches many short masks" \
  bash -c "$(declare -f no_short_masks); out=\$(for i in \$(seq 100000); do echo '::add-mask::abc'; done); no_short_masks; echo exit\$?"

STACK=INPUT_STACK_FILE=rystic.yaml
COMPOSE=INPUT_COMPOSE_FILE=compose.yaml

# --- the license ---------------------------------------------------------------
expect_fail missing-credential 'neither license nor token is set' "$STACK"
expect_fail missing-credential-names-forks 'forks' "$STACK"
expect_fail api-key-as-license 'pass it as token' "$STACK" INPUT_LICENSE="$FAKE_TOKEN"
never_echoes api-key-as-license "$FAKE_TOKEN"
expect_fail license-and-token 'set license or token, not both' "$STACK" INPUT_LICENSE="$FAKE_LICENSE" INPUT_TOKEN="$FAKE_TOKEN"
expect_ok token "$STACK" INPUT_TOKEN="$FAKE_TOKEN"
assert "token: masked" grep -qxF "::add-mask::$FAKE_TOKEN" <<<"$out"
assert "token: saves the token credential" grep -qx token "$WORK/state-token/vars/credential"
expect_ok token-with-newline "$STACK" INPUT_TOKEN="$FAKE_TOKEN"$'\n'
expect_fail token-short 'the token input is not a Rystic API key' "$STACK" INPUT_TOKEN=rys_tooshort-secret
never_echoes token-short rys_tooshort-secret
expect_fail license-as-token 'pass it as license' "$STACK" INPUT_TOKEN="$FAKE_LICENSE"
# A Compose file that never names RYSTIC_TOKEN gives its simulators no key.
echo 'services: {github: {environment: {RYSTIC_LICENSE: "${RYSTIC_LICENSE}"}}}' >"$WORK/compose-license-only.yaml"
expect_ok token-compose-no-token-var INPUT_COMPOSE_FILE=compose-license-only.yaml INPUT_TOKEN="$FAKE_TOKEN"
assert "token-compose-no-token-var: warns" grep -q '^::warning.*RYSTIC_TOKEN' <<<"$out"
for case in 'token-file:services: {github: {environment: {RYSTIC_TOKEN_FILE: "${RYSTIC_TOKEN_FILE}"}}}' \
  $'comment-only:# set RYSTIC_TOKEN later\nservices: {github: {}}'; do
  echo "${case#*:}" >"$WORK/compose-${case%%:*}.yaml"
  expect_ok "token-compose-${case%%:*}" INPUT_COMPOSE_FILE="compose-${case%%:*}.yaml" INPUT_TOKEN="$FAKE_TOKEN"
  assert "token-compose-${case%%:*}: warns" grep -q '^::warning.*RYSTIC_TOKEN' <<<"$out"
done
echo 'services: {github: {environment: {RYSTIC_TOKEN: "${RYSTIC_TOKEN}"}}}' >"$WORK/compose-token-var.yaml"
expect_ok token-compose-token-var INPUT_COMPOSE_FILE=compose-token-var.yaml INPUT_TOKEN="$FAKE_TOKEN"
assert "token-compose-token-var: no warning" bash -c '! grep -q "^::warning" <<<"$1"' _ "$out"
# A long file, where an early match must not read as a miss.
for i in $(seq 100000); do echo "x-filler-$i: line $i"; done >>"$WORK/compose-token-var.yaml"
expect_ok token-compose-long INPUT_COMPOSE_FILE=compose-token-var.yaml INPUT_TOKEN="$FAKE_TOKEN"
assert "token-compose-long: no warning" bash -c '! grep -q "^::warning" <<<"$1"' _ "$out"
never_echoes license-as-token c2lnbmF0dXJlLXNlY3JldA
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
WRAPPED_B64=$(printf '%s' "$FAKE_LICENSE_B64" | fold -w 40)
expect_ok wrapped-base64-license "$STACK" INPUT_LICENSE="$WRAPPED_B64"
assert "wrapped-base64-license: each line masked" grep -qxF "::add-mask::$(head -n 1 <<<"$WRAPPED_B64")" <<<"$out"
assert "wrapped-base64-license: signature masked" grep -qxF "::add-mask::c2lnbmF0dXJlLXNlY3JldA" <<<"$out"
assert "wrapped-base64-license: payload masked" grep -qxF "::add-mask::eyJsaWNlbnNlZSI6InRlc3QifQ" <<<"$out"
expect_ok pretty-json-masks "$STACK" INPUT_LICENSE="$(jq . <<<"$FAKE_LICENSE")"
assert "pretty-json-masks: no mask shorter than 8 characters" no_short_masks
SHORT_TAIL=$(printf '%s' "$FAKE_LICENSE_B64" | fold -w $((${#FAKE_LICENSE_B64} - 1)))
expect_ok short-tail-masks "$STACK" INPUT_LICENSE="$SHORT_TAIL"
assert "short-tail-masks: no mask shorter than 8 characters" no_short_masks
mkdir -p "$WORK/nojq"
for tool in bash env cat sed tr base64 mkdir rm dirname basename; do ln -sf "$(command -v "$tool")" "$WORK/nojq/$tool"; done
expect_fail jq-missing 'jq is not installed' "$STACK" INPUT_LICENSE="$FAKE_LICENSE" PATH="$WORK/nojq"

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
expect_fail logs-name-backslash 'logs-name' "$L" "$STACK" INPUT_LOGS_NAME='a\b'
expect_ok logs-name-space "$L" "$STACK" INPUT_LOGS_NAME='logs node 20'

# --- the logs' name ----------------------------------------------------------------
SUB='logs' STATE_OF=stack-only run_case logs-name-default GITHUB_OUTPUT="$WORK/out-a" GITHUB_JOB=test
SUB='logs' STATE_OF=stack-only run_case logs-name-default-2 GITHUB_OUTPUT="$WORK/out-b" GITHUB_JOB=test
assert "logs-name-default: names the job" grep -q '^name=rystic-logs-test-' "$WORK/out-a"
assert "logs-name-default: two uses in one run get two names" [ "$(cat "$WORK/out-a")" != "$(cat "$WORK/out-b")" ]
expect_ok logs-name-given "$L" "$STACK" INPUT_LOGS_NAME=mine
SUB='logs' STATE_OF=logs-name-given run_case logs-name-given-out GITHUB_OUTPUT="$WORK/out-c"
assert "logs-name-given: is the name" grep -qx 'name=mine' "$WORK/out-c"

# --- the registry login, with a docker that records what it is given -------------------
mkdir -p "$WORK/fakebin" "$WORK/runner-docker"
printf '%s\n' '#!/usr/bin/env bash' \
  'case $1 in' \
  '  context) echo unix:///fake.sock ;;' \
  '  login) echo "$*" >"$FAKE_DOCKER_OUT/login-args"; cat >"$FAKE_DOCKER_OUT/stdin"; cp "$DOCKER_CONFIG/config.json" "$FAKE_DOCKER_OUT/config.json" 2>/dev/null ;;' \
  'esac' 'echo "$*" >>"$FAKE_DOCKER_OUT/args"' \
  '[ -z "${FAKE_DOCKER_FAIL:-}" ] || [ "$1" != compose ] || [ "$6" = ps ] || exit 1' 'exit 0' >"$WORK/fakebin/docker"
chmod +x "$WORK/fakebin/docker"
echo '{"auths":{"ghcr.io":{"auth":"Z2hjcg=="}},"credsStore":"desktop","currentContext":"desktop-linux"}' >"$WORK/runner-docker/config.json"
expect_ok login-state "$STACK" INPUT_LICENSE="$WRAPPED_B64"
STATE_OF=login-state SUB='login' run_case login INPUT_LICENSE="$WRAPPED_B64" PATH="$WORK/fakebin:$PATH" \
  DOCKER_CONFIG="$WORK/runner-docker" FAKE_DOCKER_OUT="$WORK"
assert "login: passes" [ "$rc" = 0 ]
assert "login: sends the license as one line" [ "$(wc -l <"$WORK/stdin" | tr -d ' ')" -le 1 ]
assert "login: sends the license's JSON" grep -qxF "$FAKE_LICENSE" "$WORK/stdin"
assert "login: keeps the runner's registry logins" jq -e '.auths["ghcr.io"]' "$WORK/config.json"
assert "login: drops the runner's context and credential store" jq -e '(.currentContext == null) and (.credsStore == null)' "$WORK/config.json"
assert "login: as the license user" grep -q -- '-u license' "$WORK/login-args"
expect_ok login-token-state "$STACK" INPUT_TOKEN="$FAKE_TOKEN"
STATE_OF=login-token-state SUB='login' run_case login-token INPUT_TOKEN="$FAKE_TOKEN"$'\n' PATH="$WORK/fakebin:$PATH" FAKE_DOCKER_OUT="$WORK"
assert "login-token: passes" [ "$rc" = 0 ]
assert "login-token: as the token user" grep -q -- '-u token' "$WORK/login-args"
assert "login-token: sends the token alone" [ "$(cat "$WORK/stdin")" = "$FAKE_TOKEN" ]

# --- what the stack is given, with a rystic that records it -----------------------------
printf '%s\n' '#!/usr/bin/env bash' \
  'echo "license=${RYSTIC_LICENSE:-unset} token=${RYSTIC_TOKEN:-unset} token_file=${RYSTIC_TOKEN_FILE:-unset}" >"$FAKE_DOCKER_OUT/up-env"' \
  'echo "{\"data\":{\"project\":\"p\",\"instances\":[]}}"' >"$WORK/fakebin/rystic"
chmod +x "$WORK/fakebin/rystic"
STATE_OF=login-token-state SUB='up' run_case up-token INPUT_TOKEN="$FAKE_TOKEN" RYSTIC_LICENSE=from-the-runner RYSTIC_TOKEN_FILE=/x \
  PATH="$WORK/fakebin:$PATH" FAKE_DOCKER_OUT="$WORK"
assert "up-token: passes" [ "$rc" = 0 ]
assert "up-token: the stack gets RYSTIC_TOKEN and no RYSTIC_LICENSE" grep -qx "license=unset token=$FAKE_TOKEN token_file=unset" "$WORK/up-env"
STATE_OF=login-state SUB='up' run_case up-license INPUT_LICENSE="$FAKE_LICENSE" RYSTIC_TOKEN=from-the-runner \
  PATH="$WORK/fakebin:$PATH" FAKE_DOCKER_OUT="$WORK"
assert "up-license: passes" [ "$rc" = 0 ]
assert "up-license: the stack gets RYSTIC_LICENSE and no RYSTIC_TOKEN" grep -qx "license=$FAKE_LICENSE token=unset token_file=unset" "$WORK/up-env"
# A Compose stack builds its images every run, so a runner's old same-tag image is never what runs.
rm -f "$WORK/args"
STATE_OF=compose-only SUB='up' run_case up-compose INPUT_LICENSE="$FAKE_LICENSE" PATH="$WORK/fakebin:$PATH" FAKE_DOCKER_OUT="$WORK"
assert "up-compose: passes" [ "$rc" = 0 ]
assert "up-compose: builds" grep -qE '^compose .* up .*--build( |$)' "$WORK/args"
STATE_OF=compose-only SUB='up' run_case up-compose-fails INPUT_LICENSE="$FAKE_LICENSE" PATH="$WORK/fakebin:$PATH" \
  FAKE_DOCKER_OUT="$WORK" FAKE_DOCKER_FAIL=1
assert "up-compose-fails: fails" [ "$rc" != 0 ]
assert "up-compose-fails: names a failed build or start, not only a health timeout" grep -q 'did not build or start, or did not turn healthy within' <<<"$out"
# Teardown removes the images the run built under its own project's names.
rm -f "$WORK/args"
STATE_OF=compose-only SUB='down' run_case down-compose PATH="$WORK/fakebin:$PATH" FAKE_DOCKER_OUT="$WORK"
assert "down-compose: removes the run's built images" grep -qE '^compose .* down .*--rmi local( |$)' "$WORK/args"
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
# A start command that backgrounds the app and exits 0 leaves the wait to the URL.
# (socketserver, not http.server, whose reverse lookup stalls on some macOS hosts.)
SERVE='import sys, socketserver, http.server as h; socketserver.TCPServer(("127.0.0.1", int(sys.argv[1])), h.SimpleHTTPRequestHandler).serve_forever()'
LATE=$(free_port)
SUB='start' expect_ok app-backgrounds-itself \
  INPUT_START="(sleep 2; exec python3 -c \"\$SERVE\" $LATE) </dev/null &" SERVE="$SERVE" \
  INPUT_WAIT_FOR="http://127.0.0.1:$LATE/" INPUT_WAIT_TIMEOUT=20
SUB='down' STATE_OF=app-backgrounds-itself run_case app-backgrounds-itself-down
sleep 1
assert "app-backgrounds-itself: down stops it" bash -c "! curl -fsS -o /dev/null --max-time 2 http://127.0.0.1:$LATE/"

# --- the test command ---------------------------------------------------------------
SUB='test' expect_ok run-passes INPUT_RUN='test "$PWD" = "$WORK_DIR"' WORK_DIR="$WORK"
SUB='test' run_case run-fails INPUT_RUN='echo failing; exit 3'
assert "run-fails: exit status is the test's" [ "$rc" = 3 ]
SUB='test' run_case run-fails-early INPUT_RUN=$'false\necho never-printed'
assert "run-fails-early: a failing line fails the test" [ "$rc" != 0 ]
assert "run-fails-early: and stops it" bash -c '! grep -q never-printed <<<"$1"' _ "$out"
SUB='test' run_case run-pipefail INPUT_RUN='false | true'
assert "run-pipefail: a failure inside a pipe fails the test" [ "$rc" != 0 ]
SUB='test' run_case run-hides-license INPUT_RUN='[ -z "${RYSTIC_LICENSE:-}" ]' RYSTIC_LICENSE=x
assert "run-hides-license: the test command gets no RYSTIC_LICENSE" [ "$rc" = 0 ]
SUB='test' run_case run-hides-token INPUT_RUN='[ -z "${RYSTIC_TOKEN:-}${INPUT_TOKEN:-}" ]' RYSTIC_TOKEN=x INPUT_TOKEN=y
assert "run-hides-token: the test command gets no token" [ "$rc" = 0 ]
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
