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
expect_fail missing-credential-names-the-secret 'add your Rystic API key as the repository secret RYSTIC_TOKEN' "$STACK"
assert "missing-credential: says where to create a key" grep -qF 'https://www.rystic.ai/account/api-keys' <<<"$out"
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
mkdir -p "$WORK/empty"
expect_fail no-stack 'no rystic.yaml in' "$L" INPUT_WORKING_DIRECTORY="$WORK/empty"
assert "no-stack: says to commit the file rystic compose up writes" grep -qF 'run rystic compose up on your machine and commit' <<<"$out"
assert "no-stack: names stack-file and compose-file" grep -qF 'or set stack-file or compose-file' <<<"$out"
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
# The name is out before anything that can fail, so the uploads never fall back to one name.
expect_ok logs-name-first-state "$L" "$STACK"
rm -rf "$WORK/state-logs-name-first-state/logs" && : >"$WORK/state-logs-name-first-state/logs"
SUB='logs' STATE_OF=logs-name-first-state run_case logs-name-first GITHUB_OUTPUT="$WORK/out-d" GITHUB_JOB=test
assert "logs-name-first: names the artifact though the logs could not be written" grep -q '^name=rystic-logs-test-' "$WORK/out-d"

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

# --- rystic compose: neither file set, and rystic.yaml in the working directory ------
mkdir -p "$WORK/app" "$WORK/rc"
touch "$WORK/app/rystic.yaml"
APP=INPUT_WORKING_DIRECTORY=$WORK/app
T=INPUT_TOKEN=$FAKE_TOKEN
expect_ok rystic-compose "$T" "$APP"
assert "rystic-compose: saves the rystic-compose mode" grep -qx rystic-compose "$WORK/state-rystic-compose/vars/mode"
assert "rystic-compose: saves rystic.yaml" grep -qxF "$WORK/app/rystic.yaml" "$WORK/state-rystic-compose/vars/file"
expect_ok rystic-compose-latest "$T" "$APP" INPUT_RYSTIC_VERSION=latest
expect_ok rystic-compose-cli-0.0.45 "$T" "$APP" INPUT_RYSTIC_VERSION=0.0.45
# Compared as numbers: 0.0.100 is newer than 0.0.45, 0.0.9 older.
expect_ok rystic-compose-cli-0.0.100 "$T" "$APP" INPUT_RYSTIC_VERSION=0.0.100
expect_ok rystic-compose-cli-1.0.0 "$T" "$APP" INPUT_RYSTIC_VERSION=1.0.0
for v in 0.0.44 0.0.9 0.0.4 0.0.43; do
  expect_fail "rystic-compose-cli-$v" 'rystic compose needs rystic-version 0.0.45 or newer' "$T" "$APP" INPUT_RYSTIC_VERSION=$v
done
expect_fail rystic-compose-strict 'strict applies to a stack-file' "$T" "$APP" INPUT_STRICT=true
# A file input wins over the rystic.yaml beside it.
expect_ok stack-file-beside-rystic-yaml "$T" "$APP" INPUT_STACK_FILE=rystic.yaml
assert "stack-file-beside-rystic-yaml: keeps the stack mode" grep -qx stack "$WORK/state-stack-file-beside-rystic-yaml/vars/mode"

# A rystic that records how it was called, in place of the CLI.
mkdir -p "$WORK/fakecompose"
printf '%s\n' '#!/usr/bin/env bash' \
  'echo "$*" >>"$FAKE_OUT/rystic-args"' \
  'echo "pwd=$PWD project=${COMPOSE_PROJECT_NAME:-unset} license=${RYSTIC_LICENSE:-unset} token=${RYSTIC_TOKEN:-unset}" >>"$FAKE_OUT/rystic-env"' \
  'case " $* " in' \
  '  *" up "*) [ -z "${FAKE_UP_EXIT:-}" ] || { echo "resend is detected but not in rystic.yaml" >&2; exit "$FAKE_UP_EXIT"; }; mkdir -p .rystic && : >.rystic/docker-compose.yaml ;;' \
  '  *" down "*) [ -z "${FAKE_RESULTS+x}" ] || printf "%s" "$FAKE_RESULTS" >.rystic/results.json ;;' \
  '  *" logs "*) echo "a service log line" ;;' \
  '  *" ps "*) echo "NAME STATUS" ;;' \
  'esac' >"$WORK/fakecompose/rystic"
chmod +x "$WORK/fakecompose/rystic"
FC=PATH=$WORK/fakecompose:$PATH
RC_OUT=FAKE_OUT=$WORK/rc
expect_ok rystic-compose-up-state "$T" "$APP" GITHUB_RUN_ID=42 GITHUB_JOB=test GITHUB_RUN_ATTEMPT=1
STATE_OF=rystic-compose-up-state SUB='up' run_case rystic-compose-up "$T" RYSTIC_LICENSE=from-the-runner "$FC" "$RC_OUT"
assert "rystic-compose-up: passes" [ "$rc" = 0 ]
assert "rystic-compose-up: runs rystic compose --frozen up, detached and built" grep -qx 'compose --frozen up -d --build --wait-timeout 5' "$WORK/rc/rystic-args"
assert "rystic-compose-up: in the working directory, under the run's own project, with the token alone" \
  grep -qxF "pwd=$WORK/app project=rystic-42-test-1 license=unset token=$FAKE_TOKEN" "$WORK/rc/rystic-env"
assert "rystic-compose-up: the overlay is there" [ -f "$WORK/app/.rystic/docker-compose.yaml" ]
rm -f "$WORK/rc/"*
SUB='logs' STATE_OF=rystic-compose-up-state run_case rystic-compose-logs "$FC" "$RC_OUT"
assert "rystic-compose-logs: passes" [ "$rc" = 0 ]
assert "rystic-compose-logs: lists the services" grep -qx 'compose ps -a' "$WORK/rc/rystic-args"
assert "rystic-compose-logs: writes their logs" grep -qF 'a service log line' "$WORK/state-rystic-compose-up-state/logs/compose.log"
assert "rystic-compose-logs: under the run's project" grep -q 'project=rystic-42-test-1' "$WORK/rc/rystic-env"
rm -f "$WORK/rc/"*
SUB='down' STATE_OF=rystic-compose-up-state run_case rystic-compose-down "$FC" "$RC_OUT" FAKE_RESULTS='{"schema":1}'
assert "rystic-compose-down: passes" [ "$rc" = 0 ]
assert "rystic-compose-down: runs rystic compose down, removing the run's volumes and built images" \
  grep -qx 'compose down -v --remove-orphans --rmi local' "$WORK/rc/rystic-args"
assert "rystic-compose-down: under the run's project" grep -q "^pwd=$WORK/app project=rystic-42-test-1 " "$WORK/rc/rystic-env"
assert "rystic-compose-down: without the credential" grep -q 'license=unset token=unset' "$WORK/rc/rystic-env"
assert "rystic-compose-down: the CLI wrote its results" [ -f "$WORK/app/.rystic/results.json" ]

# An up the pin refuses fails with the CLI's own words, and down then has nothing to stop.
mkdir -p "$WORK/app2" && touch "$WORK/app2/rystic.yaml"
rm -f "$WORK/rc/"*
expect_ok rystic-compose-refused-state "$T" INPUT_WORKING_DIRECTORY="$WORK/app2"
STATE_OF=rystic-compose-refused-state SUB='up' run_case rystic-compose-refused "$T" "$FC" "$RC_OUT" FAKE_UP_EXIT=1
assert "rystic-compose-refused: fails" [ "$rc" != 0 ]
assert "rystic-compose-refused: says rystic compose up failed" grep -qF '::error title=rystic-action::rystic compose up exited 1' <<<"$out"
assert "rystic-compose-refused: shows what the CLI said" grep -qF 'resend is detected but not in rystic.yaml' <<<"$out"
rm -f "$WORK/rc/"*
SUB='down' STATE_OF=rystic-compose-refused-state run_case rystic-compose-refused-down "$FC" "$RC_OUT"
assert "rystic-compose-refused-down: passes" [ "$rc" = 0 ]
assert "rystic-compose-refused-down: runs no rystic compose down with no overlay" [ ! -e "$WORK/rc/rystic-args" ]

# --- the report: outcome, failing step and results ---------------------------------
OK_STEPS=(OUTCOME_INSTALL=success OUTCOME_LOGIN=success OUTCOME_UP=success OUTCOME_START=success)
CLI_RESULTS='{"schema":1,"simulators":[{"name":"pay","product":"stripe-twin","requests":12,"errors":1,"unmatched":2,"unsupported":[{"method":"POST","route":"/v1/terminal/readers","requests":2}]}],"gateway":{"tallied":true,"started_at":"2026-11-12T17:00:00Z","refused_hosts":[{"host":"api.resend.com","requests":3,"simulated_by":["resend-twin"],"add":["resend"]}],"truncated":false}}'
# report_case NAME STATE RESULTS VAR=VALUE...: writes RESULTS (unless "-") as the
# CLI's results file, dated $RESULTS_STAMP (default after the up), then runs
# report in STATE.
report_case() {
  local name=$1 state=$2 results=$3
  shift 3
  rm -f "$WORK/app/.rystic/results.json" "$WORK/summary-$name" "$WORK/output-$name"
  if [ "$results" != - ]; then
    printf '%s' "$results" >"$WORK/app/.rystic/results.json"
    touch -t "${RESULTS_STAMP:-203001010000}" "$WORK/app/.rystic/results.json"
  fi
  SUB='report' STATE_OF=$state run_case "$name" GITHUB_STEP_SUMMARY="$WORK/summary-$name" GITHUB_OUTPUT="$WORK/output-$name" "$@"
}
RESULTS_OUT=$WORK/state-rystic-compose-up-state/results.json

report_case report-passed rystic-compose-up-state "$CLI_RESULTS" "${OK_STEPS[@]}" OUTCOME_RUN=success
assert "report-passed: passes" [ "$rc" = 0 ]
assert "report-passed: outcome passed" grep -qx 'outcome=passed' "$WORK/output-report-passed"
assert "report-passed: no failing step" grep -qx 'failing-step=' "$WORK/output-report-passed"
assert "report-passed: names the results file" grep -qxF "results=$RESULTS_OUT" "$WORK/output-report-passed"
assert "report-passed: keeps the CLI's results and adds the outcome" \
  jq -e '.schema == 1 and .outcome == "passed" and .failing_step == null and .simulators[0].name == "pay" and .gateway.refused_hosts[0].host == "api.resend.com"' "$RESULTS_OUT"
assert "report-passed: writes the outcome into .rystic/results.json too" jq -e '.outcome == "passed" and .simulators[0].requests == 12' "$WORK/app/.rystic/results.json"
assert "report-passed: the summary says it passed" grep -qF 'Rystic: passed' "$WORK/summary-report-passed"
assert "report-passed: the summary has the simulator's counts" grep -qF '| pay | stripe-twin | 12 | 1 | 2 | 2 |' "$WORK/summary-report-passed"
assert "report-passed: the summary names the unsupported call" grep -qF 'POST /v1/terminal/readers' "$WORK/summary-report-passed"
assert "report-passed: the summary says how to add the refused host's simulator" grep -qF 'rystic compose add resend' "$WORK/summary-report-passed"

# The step that failed is the first that did not succeed.
for c in 'run:failure:failed:run' 'start:failure:failed:start' 'up:failure:failed:up' 'login:failure:failed:login' \
  'install:failure:failed:install' 'run:cancelled:cancelled:run' 'up:cancelled:cancelled:up'; do
  IFS=: read -r step result want_outcome want_step <<<"$c"
  args=(OUTCOME_INSTALL=success OUTCOME_LOGIN=success OUTCOME_UP=success OUTCOME_START=success OUTCOME_RUN=success)
  hit=0
  for i in "${!args[@]}"; do
    s=$(tr '[:upper:]' '[:lower:]' <<<"${args[$i]%%=*}")
    s=${s#outcome_}
    if [ "$s" = "$step" ]; then args[i]="${args[$i]%%=*}=$result" hit=1
    elif [ "$hit" = 1 ]; then args[i]="${args[$i]%%=*}=skipped"; fi
  done
  report_case "report-$step-$result" rystic-compose-up-state "$CLI_RESULTS" "${args[@]}"
  assert "report-$step-$result: passes" [ "$rc" = 0 ]
  assert "report-$step-$result: outcome $want_outcome" grep -qx "outcome=$want_outcome" "$WORK/output-report-$step-$result"
  assert "report-$step-$result: failing step $want_step" grep -qx "failing-step=$want_step" "$WORK/output-report-$step-$result"
  assert "report-$step-$result: in the results" jq -e --arg o "$want_outcome" --arg s "$want_step" '.outcome == $o and .failing_step == $s' "$RESULTS_OUT"
  assert "report-$step-$result: in the summary" grep -qF "Rystic: $want_outcome at $want_step" "$WORK/summary-report-$step-$result"
done

# A results file older than this run's up is an earlier run's: never this run's counts.
RESULTS_STAMP=200001010000 report_case report-stale rystic-compose-up-state "$CLI_RESULTS" "${OK_STEPS[@]}" OUTCOME_RUN=success
assert "report-stale: passes" [ "$rc" = 0 ]
assert "report-stale: counts nothing" jq -e '.simulators == [] and .gateway.tallied == false and .outcome == "passed"' "$RESULTS_OUT"
assert "report-stale: leaves the earlier run's file alone" jq -e 'has("outcome") | not' "$WORK/app/.rystic/results.json"
assert "report-stale: the summary says no counts were written" grep -qF 'wrote no results for this run' "$WORK/summary-report-stale"
report_case report-missing rystic-compose-up-state - "${OK_STEPS[@]}" OUTCOME_RUN=failure
assert "report-missing: passes" [ "$rc" = 0 ]
assert "report-missing: counts nothing" jq -e '.simulators == [] and .gateway.tallied == false and .outcome == "failed" and .failing_step == "run"' "$RESULTS_OUT"
assert "report-missing: writes no .rystic/results.json" [ ! -e "$WORK/app/.rystic/results.json" ]

# A results file this action cannot read is reported and set aside, never a crash.
for c in 'empty:' 'null:null' 'array:[]' 'string:"x"' 'not-json:{"schema":1' 'schema-2:{"schema":2,"simulators":[]}' \
  'schema-string:{"schema":"1"}' 'no-schema:{"simulators":[]}' 'simulators-string:{"schema":1,"simulators":"x"}' \
  'gateway-array:{"schema":1,"gateway":[]}' 'two-documents:{"schema":1} {"schema":1}' \
  'tallied-no-simulators:{"schema":1,"gateway":{"tallied":true}}' \
  'simulators-null:{"schema":1,"simulators":null,"gateway":{"tallied":true,"refused_hosts":[]}}' \
  'hosts-object:{"schema":1,"simulators":[],"gateway":{"tallied":true,"refused_hosts":{"k":{"host":"h"}}}}' \
  'tallied-no-hosts:{"schema":1,"simulators":[],"gateway":{"tallied":true}}' \
  'hosts-null:{"schema":1,"simulators":[],"gateway":{"tallied":true,"refused_hosts":null}}' \
  'hosts-false:{"schema":1,"simulators":[],"gateway":{"tallied":true,"refused_hosts":false}}'; do
  name=report-bad-${c%%:*}
  report_case "$name" rystic-compose-up-state "${c#*:}" "${OK_STEPS[@]}" OUTCOME_RUN=success
  assert "$name: passes" [ "$rc" = 0 ]
  assert "$name: warns" grep -q '^::warning title=rystic-action::.*results.json' <<<"$out"
  assert "$name: counts nothing" jq -e '.schema == 1 and .simulators == [] and .gateway.tallied == false and .outcome == "passed"' "$RESULTS_OUT"
  assert "$name: leaves the CLI's file as it was" [ "$(cat "$WORK/app/.rystic/results.json")" = "${c#*:}" ]
done
# Sparse and odd entries still render: missing counts, nulls, deep nesting, and markup in a route.
SPARSE='{"schema":1,"simulators":[null,5,{"name":"pay"},{"name":"a|b","product":"x`y","unsupported":[null,{"method":"GET","route":"/a|b`c\nd"}]},{"name":"p\\|q","product":"/a<!--b&"}],"gateway":{"tallied":true,"refused_hosts":[null,{"host":"h.example"},{"host":"g.example","add":[]},{"host":"c.example","add":["a&b`c"]},{"host":"two.example","add":["one","two"]}],"deep":[[[[[[[[[[{"x":1}]]]]]]]]]]},"extra":{"kept":true}}'
report_case report-sparse rystic-compose-up-state "$SPARSE" "${OK_STEPS[@]}" OUTCOME_RUN=success
assert "report-sparse: passes" [ "$rc" = 0 ]
assert "report-sparse: keeps every key it does not know" jq -e '.extra.kept == true and (.gateway.deep | type == "array")' "$RESULTS_OUT"
assert "report-sparse: a missing count is 0" grep -qF '| pay |  | 0 | 0 | 0 | 0 |' "$WORK/summary-report-sparse"
assert "report-sparse: a table cell holds no bare |" grep -qF '| a\|b |' "$WORK/summary-report-sparse"
assert "report-sparse: a route on one line, without backticks" grep -qF 'GET /a\|bc d' "$WORK/summary-report-sparse"
assert "report-sparse: a product without backticks" grep -qF '| xy |' "$WORK/summary-report-sparse"
assert "report-sparse: a refused host with no simulator" grep -qF 'h.example' "$WORK/summary-report-sparse"
assert "report-sparse: a backslash before | cannot end the cell" grep -qF '| p\\\|q |' "$WORK/summary-report-sparse"
assert "report-sparse: HTML is escaped" grep -qF '| /a&lt;!--b&amp; |' "$WORK/summary-report-sparse"
assert "report-sparse: a code span holds its text as is, without backticks" grep -qF '`rystic compose add a&bc`' "$WORK/summary-report-sparse"
assert "report-sparse: two simulators for one host are alternatives" grep -qF '`rystic compose add one` or `rystic compose add two`' "$WORK/summary-report-sparse"
# The CLI's own file when the gateway kept no count says so, unlike a file mode's.
report_case report-no-count rystic-compose-up-state '{"schema":1,"simulators":[],"gateway":{"tallied":false,"refused_hosts":[]}}' "${OK_STEPS[@]}" OUTCOME_RUN=success
assert "report-no-count: passes" [ "$rc" = 0 ]
assert "report-no-count: says the gateway kept no count" grep -qF 'The gateway kept no count of this run' "$WORK/summary-report-no-count"
assert "report-no-count: writes the outcome into .rystic/results.json" jq -e '.outcome == "passed" and .gateway.tallied == false' "$WORK/app/.rystic/results.json"

# The file modes have no CLI results: the report still writes the outcome.
expect_ok report-stack-state "$L" "$STACK"
SUB='report' STATE_OF=report-stack-state run_case report-stack GITHUB_OUTPUT="$WORK/output-report-stack" "${OK_STEPS[@]}" OUTCOME_RUN=failure
assert "report-stack: passes" [ "$rc" = 0 ]
assert "report-stack: outcome failed at run" jq -e '.schema == 1 and .simulators == [] and .gateway.tallied == false and .outcome == "failed" and .failing_step == "run"' \
  "$WORK/state-report-stack-state/results.json"
assert "report-stack: no summary without GITHUB_STEP_SUMMARY, and no error" bash -c '! grep -q "^::error" <<<"$1"' _ "$out"

# --- the test reports: each failing test's name, file and line ---------------------
# The reports under test/fixture/junit are what pytest, Jest, Vitest and
# go-junit-report wrote for the app beside them, on a runner at /home/runner/work/app/app.
JREPO=$WORK/junit-repo
cp -R "$ROOT/test/fixture/junit/app" "$JREPO"
git -C "$JREPO" init -q && git -C "$JREPO" add -A
mkdir -p "$JREPO/reports"
READER=$ROOT/scripts/test-results.py
# junit NAME FIXTURE JQ: the reader, given only FIXTURE, prints JSON JQ holds true of.
junit() {
  rm -f "$JREPO"/reports/*
  cp "$ROOT/test/fixture/junit/$2" "$JREPO/reports/"
  out=$(python3 "$READER" "$JREPO" "$JREPO" 0 'reports/*.xml' 2>&1)
  rc=$?
  assert "$1" jq -e "$3" <<<"$out"
}
# read_reports ARGS...: the reader's JSON for the reports in $JREPO named by ARGS.
read_reports() { out=$(python3 "$READER" "$JREPO" "$JREPO" 0 "$@" 2>&1); rc=$?; printf '%s' "$out"; }
junit junit-pytest pytest.xml '.total == 4 and .passed == 1 and .failed == 3 and .skipped == 0 and .unreadable == 0'
junit junit-pytest-assert pytest.xml '.failures[0] | .name == "test_charges_the_card" and .file == "tests/test_billing.py" and .line == 10 and .message == "assert 402 == 200"'
junit junit-pytest-in-test-file pytest.xml '.failures[1] | .name == "test_refuses_a_large_charge" and .file == "tests/test_billing.py" and .line == 14 and (.details | contains("card declined"))'
junit junit-pytest-class pytest.xml '.failures[2] | .name == "test_refunds_the_charge" and .suite == "tests.test_billing.TestRefunds" and .file == "tests/test_billing.py" and .line == 19'
junit junit-pytest-xunit1 pytest-xunit1.xml '[.failures[] | "\(.file):\(.line)"] == ["tests/test_billing.py:10", "tests/test_billing.py:14", "tests/test_billing.py:19"]'
junit junit-jest jest.xml '.total == 2 and .failed == 1 and (.failures[0] | .name == "billing charges the card" and .file == "src/billing.test.js" and .line == 8 and (.message | startswith("Error: expect(received)")))'
junit junit-jest-file jest-file.xml '.failures[0] | .file == "src/billing.test.js" and .line == 8'
junit junit-vitest vitest.xml '.failures[0] | .name == "charges the card" and .file == "vt/billing.spec.ts" and .line == 8 and (.seconds | type == "number")'
junit junit-go go.xml '.total == 2 and (.failures[0] | .name == "TestCharge" and .file == "billing/charge_test.go" and .line == 7)'
rm -f "$JREPO"/reports/*
# A report from before the tests started is an earlier run's.
cp "$ROOT/test/fixture/junit/go.xml" "$JREPO/reports/"
touch -t 200001010000 "$JREPO/reports/go.xml"
assert "junit-stale: an older report is not read" [ "$(python3 "$READER" "$JREPO" "$JREPO" 1000000000 'reports/*.xml')" = null ]
assert "junit-none: no report is null" [ "$(read_reports 'nothing/*.xml')" = null ]
assert "junit-dir: a directory reads its .xml files" jq -e '.total == 2' <<<"$(read_reports reports)"
assert "junit-twice: one report named twice is read once" jq -e '.total == 2' <<<"$(read_reports reports './reports/*.xml')"
printf '<testsuite><testcase name="a"><failure' >"$JREPO/reports/broken.xml"
assert "junit-broken: an unreadable report is counted, the others read" jq -e '.unreadable == 1 and .total == 2' <<<"$(read_reports 'reports/*.xml')"
rm -f "$JREPO"/reports/*
# A path outside the repository, or one in two places, is no file.
printf '<testsuite><testcase name="t" classname="x"><failure message="m">at /elsewhere/lib.js:3:1</failure></testcase><testcase name="u" classname="y"><failure>billing.py:2: boom</failure></testcase></testsuite>' >"$JREPO/reports/odd.xml"
mkdir -p "$JREPO/other" && cp "$JREPO/src/billing.py" "$JREPO/other/" && git -C "$JREPO" add other
assert "junit-unlocated: no file it cannot find, or cannot tell apart" \
  jq -e '[.failures[] | [.file, .line]] == [[null, null], [null, null]]' <<<"$(read_reports 'reports/*.xml')"
rm -f "$JREPO"/reports/*
# A file attribute under internal/ or /usr/src/app is the test's own; a stack frame under /usr/lib is not.
mkdir -p "$JREPO/internal/pay" && printf 'x\n' >"$JREPO/internal/pay/pay_test.py" && git -C "$JREPO" add internal
mkdir -p "$JREPO/pkg" && printf 'x\n' >"$JREPO/pkg/panic.go" && git -C "$JREPO" add pkg
mkdir -p "$JREPO/gems/billing" && printf 'x\n' >"$JREPO/gems/billing/charge_test.rb" && git -C "$JREPO" add gems
printf '<testsuite><testcase name="g"><failure>/usr/local/go/src/runtime/panic.go:770</failure></testcase><testcase name="r"><failure>/usr/src/app/gems/billing/charge_test.rb:12</failure></testcase></testsuite>' >"$JREPO/reports/go-runtime.xml"
assert "junit-toolchain: a Go toolchain frame is no file, the app's own gems/ is" \
  jq -e '[.failures[].file] == [null, "gems/billing/charge_test.rb"]' <<<"$(read_reports 'reports/*.xml')"
rm -f "$JREPO"/reports/*
printf '<testsuite><testcase name="a" file="internal/pay/pay_test.py"><failure message="m"/></testcase><testcase name="b" file="/usr/src/app/tests/test_billing.py"><failure message="m"/></testcase><testcase name="c"><failure>File "/usr/lib/python3.12/src/billing.test.js", line 3</failure></testcase></testsuite>' >"$JREPO/reports/paths.xml"
assert "junit-paths: the test's own file under internal/ and /usr/src/app, no stdlib frame" \
  jq -e '[.failures[].file] == ["internal/pay/pay_test.py", "tests/test_billing.py", null]' <<<"$(read_reports 'reports/*.xml')"
rm -f "$JREPO"/reports/*
python3 -c 'print("<testsuite>" + "".join(f"<testcase name=\"t{i}\"><failure message=\"m\"/></testcase>" for i in range(40)) + "</testsuite>")' >"$JREPO/reports/many.xml"
assert "junit-many: keeps 30 failures and counts the rest" \
  jq -e '.failed == 40 and (.failures | length) == 30 and .more_failures == 10' <<<"$(read_reports 'reports/*.xml')"
rm -f "$JREPO"/reports/*
# A long run of text with no break in a failure reads in seconds, not hours.
python3 -c 'print("<testsuite><testcase name=\"t\"><failure>" + "a" * 300000 + "</failure></testcase></testsuite>")' >"$JREPO/reports/long.xml"
started=$(date +%s)
assert "junit-long-token: read" jq -e '.failed == 1' <<<"$(read_reports 'reports/*.xml')"
assert "junit-long-token: within seconds" [ $(($(date +%s) - started)) -lt 10 ]
rm -f "$JREPO"/reports/*
# An odd attribute loses only its own field, and a long name is cut.
python3 -c 'print("<testsuite><testcase name=\"n" + "x" * 5000 + "\" line=\"²\" file=\"src/billing.py\" time=\"NaN\"><failure message=\"m\"/></testcase><testcase name=\"b\" time=\"1e999\"><failure/></testcase></testsuite>")' >"$JREPO/reports/odd.xml"
read_reports 'reports/*.xml' >/dev/null
assert "junit-odd-attrs: each case kept, as valid JSON" jq -e '.failed == 2 and ([.failures[].seconds] == [null, null]) and .failures[0].line == null' <<<"$out"
assert "junit-odd-attrs: a long name is cut" jq -e '(.failures[0].name | length) <= 1000' <<<"$out"
rm -f "$JREPO"/reports/*

# The report step adds the tests to results.json; a report from before the
# tests started is left out.
touch "$JREPO/rystic.yaml"
expect_ok junit-check "$L" "$STACK" INPUT_TEST_RESULTS='reports/*.xml' INPUT_WORKING_DIRECTORY="$JREPO"
printf '%s' 0 >"$WORK/state-junit-check/vars/test_started"
cp "$ROOT/test/fixture/junit/pytest.xml" "$JREPO/reports/"
SUB='report' STATE_OF=junit-check run_case junit-report "${OK_STEPS[@]}" OUTCOME_RUN=failure
assert "junit-report: passes" [ "$rc" = 0 ]
assert "junit-report: the tests are in results.json" \
  jq -e '.outcome == "failed" and .tests.failed == 3 and .tests.failures[0].file == "tests/test_billing.py"' "$WORK/state-junit-check/results.json"
# Thirty long failures make more JSON than one argument may hold on Linux.
rm -f "$JREPO"/reports/*
python3 -c 'print("<testsuite>" + "".join(f"<testcase name=\"t{i}\"><failure>" + "\u00e9" * 4500 + "</failure></testcase>" for i in range(30)) + "</testsuite>")' >"$JREPO/reports/big.xml"
SUB='report' STATE_OF=junit-check run_case junit-report-big "${OK_STEPS[@]}" OUTCOME_RUN=failure
assert "junit-report-big: passes" [ "$rc" = 0 ]
assert "junit-report-big: all thirty in results.json" jq -e '.tests.failed == 30' "$WORK/state-junit-check/results.json"
printf '%s' 4000000000 >"$WORK/state-junit-check/vars/test_started"
SUB='report' STATE_OF=junit-check run_case junit-report-stale "${OK_STEPS[@]}" OUTCOME_RUN=failure
assert "junit-report-stale: no tests from before the run" jq -e 'has("tests") | not' "$WORK/state-junit-check/results.json"
assert "junit-report-stale: and says so" grep -qF 'no test report matched reports/*.xml' <<<"$out"
rm -f "$WORK/state-junit-check/vars/test_started"
SUB='test' STATE_OF=junit-check run_case junit-test INPUT_RUN=
assert "junit-test: test notes when the tests started" grep -qE '^[0-9]+$' "$WORK/state-junit-check/vars/test_started"
rm -f "$JREPO"/reports/*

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

# --- posting the results to the Shipyard GitHub App ------------------------------------
expect_fail post-results-not-boolean 'post-results must be true or false, not yes' "$L" "$STACK" INPUT_POST_RESULTS=yes
expect_ok post-check "$L" "$STACK" INPUT_POST_RESULTS=true INPUT_RUN='printf "line %s\n" $(seq 1 5); echo to-stderr >&2; exit 5'
SUB='test' STATE_OF=post-check run_case post-test INPUT_RUN=
cp "$WORK/state-post-check/test.log" "$WORK/post-test.log"
assert "post-test: the test's exit status is kept" [ "$rc" = 5 ]
assert "post-test: its output still reaches the log" grep -qx 'line 5' <<<"$out"
assert "post-test: and is saved, stderr too" grep -qx 'to-stderr' "$WORK/state-post-check/test.log"
SUB='report' STATE_OF=post-check run_case post-report "${OK_STEPS[@]}" OUTCOME_RUN=failure
assert "post-report: passes" [ "$rc" = 0 ]
# A process the test command leaves running does not hold the step open.
expect_ok post-bg-check "$L" "$STACK" INPUT_POST_RESULTS=true INPUT_RUN='sleep 20 & echo started'
bg_start=$SECONDS
env -i PATH="$PATH" HOME="$HOME" RUNNER_TEMP="$WORK" RYSTIC_ACTION_STATE="$WORK/state-post-bg-check" \
  bash "$SCRIPT" test >"$WORK/post-test-bg.out" 2>&1
bg_rc=$? bg_took=$((SECONDS - bg_start))
assert "post-test-bg: exits 0" [ "$bg_rc" = 0 ]
assert "post-test-bg: within seconds, not when the process ends" [ "$bg_took" -lt 12 ]
assert "post-test-bg: its output is saved" grep -qx 'started' "$WORK/state-post-bg-check/test.log"
# A test log that cannot be written never fails a passing test.
expect_ok post-unwritable-check "$L" "$STACK" INPUT_POST_RESULTS=true INPUT_RUN='echo fine'
mkdir -p "$WORK/state-post-unwritable-check/test.log"
SUB='test' STATE_OF=post-unwritable-check run_case post-unwritable INPUT_RUN=
assert "post-unwritable: the test's status is kept" [ "$rc" = 0 ]
assert "post-unwritable: its output still reaches the log" grep -qx 'fine' <<<"$out"
# Without post-results, the test's output is not saved.
expect_ok post-off-check "$L" "$STACK"
SUB='test' STATE_OF=post-off-check run_case post-off-test INPUT_RUN=
assert "post-off-test: saves no test output" [ ! -e "$WORK/state-post-off-check/test.log" ]

# A fake GitHub OIDC endpoint and Shipyard: each records what it was sent,
# and Shipyard answers $WORK/shipyard-status with $WORK/shipyard-answer.
cat >"$WORK/fake-shipyard.py" <<'PY'
import json, sys, http.server, socketserver, urllib.parse
work = sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        with open(work + "/oidc-request", "w") as f:
            f.write(self.headers.get("Authorization", "") + "\n" + u.query + "\n")
        body = json.dumps({"value": "oidc-header.oidc-claims.oidc-signature"}).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        data = self.rfile.read(n)
        with open(work + "/shipyard-body", "wb") as f: f.write(data)
        with open(work + "/shipyard-auth", "w") as f: f.write(self.headers.get("Authorization", ""))
        status = int(open(work + "/shipyard-status").read())
        body = open(work + "/shipyard-answer", "rb").read()
        self.send_response(status); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
socketserver.TCPServer.allow_reuse_address = True
socketserver.TCPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
SHIPYARD_PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
python3 "$WORK/fake-shipyard.py" "$SHIPYARD_PORT" "$WORK" >/dev/null 2>&1 &
SHIPYARD_PID=$!
trap 'rm -rf "$WORK"; [ -z "${SERVER_PID:-}" ] || kill "$SERVER_PID" 2>/dev/null; [ -z "${SHIPYARD_PID:-}" ] || kill "$SHIPYARD_PID" 2>/dev/null' EXIT
for _ in $(seq 50); do curl -fsS -o /dev/null "http://127.0.0.1:$SHIPYARD_PORT/up" 2>/dev/null && break; sleep 0.1; done
OIDC=(ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$SHIPYARD_PORT/token?api-version=2.0" ACTIONS_ID_TOKEN_REQUEST_TOKEN=request-token-1234
  RYSTIC_RESULTS_URL="http://127.0.0.1:$SHIPYARD_PORT/v1/results")
# test_log: stdin becomes the post-check run's test log, all of it read by post.
test_log() {
  cat >"$WORK/state-post-check/test.log"
  wc -c <"$WORK/state-post-check/test.log" | tr -d ' ' >"$WORK/state-post-check/vars/test_log_bytes"
}
post_case() {
  local name=$1 status=$2 answer=$3
  shift 3
  printf '%s' "$status" >"$WORK/shipyard-status"
  printf '%s' "$answer" >"$WORK/shipyard-answer"
  rm -f "$WORK/shipyard-body" "$WORK/shipyard-auth" "$WORK/oidc-request"
  SUB='post' STATE_OF=post-check run_case "$name" "$@"
}

post_case post-ok 200 '{"check_run_url":"https://github.com/acme/web/runs/9","comment_url":null}' "${OIDC[@]}"
assert "post-ok: passes" [ "$rc" = 0 ]
assert "post-ok: asks GitHub for a token with the request token" grep -qx 'bearer request-token-1234' "$WORK/oidc-request"
assert "post-ok: for Shipyard's audience" grep -qiF 'api-version=2.0&audience=https%3A%2F%2Fapp.rystic.ai' "$WORK/oidc-request"
assert "post-ok: sends the OIDC token to Shipyard" [ "$(cat "$WORK/shipyard-auth")" = 'Bearer oidc-header.oidc-claims.oidc-signature' ]
assert "post-ok: sends the outcome, step, results and log" jq -e '.outcome == "failed" and .failing_step == "run"
  and .results.outcome == "failed" and (.log_tail | contains("line 5"))
  and (.duration_seconds | type == "number" and . >= 0)' "$WORK/shipyard-body"
assert "post-ok: sends no command, which may hold a secret" jq -e 'has("command") | not' "$WORK/shipyard-body"
assert "post-ok: names the check" grep -qF 'https://github.com/acme/web/runs/9' <<<"$out"
assert "post-ok: masks the OIDC token" grep -qx '::add-mask::oidc-header.oidc-claims.oidc-signature' <<<"$out"
never_echoes "post-ok: OIDC token" 'oidc-header.oidc-claims.oidc-signature'
never_echoes "post-ok: request token" 'request-token-1234'
assert "post-ok: leaves no payload behind" [ ! -e "$WORK/state-post-check/post.json" ]

post_case post-refused 403 '{"error":"Shipyard is not installed on acme/web"}' "${OIDC[@]}"
assert "post-refused: never fails the run" [ "$rc" = 0 ]
assert "post-refused: warns with Shipyard's reason" grep -qF '::warning title=rystic-action::Shipyard did not take the results (HTTP 403): Shipyard is not installed on acme/web' <<<"$out"

post_case post-no-permission 200 '{}'
assert "post-no-permission: never fails the run" [ "$rc" = 0 ]
assert "post-no-permission: says what to add" grep -qF 'id-token: write' <<<"$out"
assert "post-no-permission: sends nothing" [ ! -e "$WORK/shipyard-body" ]

post_case post-unreachable 200 '{}' "${OIDC[@]}" RYSTIC_RESULTS_URL="http://127.0.0.1:$CLOSED/v1/results"
assert "post-unreachable: never fails the run" [ "$rc" = 0 ]
assert "post-unreachable: warns" grep -qF '::warning title=rystic-action::Shipyard did not take the results' <<<"$out"

# A secret the test printed, held by a variable whose name says so, is not sent.
printf 'calling with sk_live_abcdef123456 now\nshort=abc\n' | test_log
post_case post-redacts 200 '{"check_run_url":"u"}' "${OIDC[@]}" STRIPE_SECRET_KEY=sk_live_abcdef123456 MY_KEY=abc PLAIN=sk_live_abcdef123456x
assert "post-redacts: passes" [ "$rc" = 0 ]
assert "post-redacts: replaces the secret" jq -e '.log_tail == "calling with *** now\nshort=abc\n"' "$WORK/shipyard-body"
# The longer of two overlapping secrets goes whole, and a multi-line secret line by line.
printf 'x abcdefghSECRETTAIL y\nkey line: QQQQQQQQQQQQQQQQ\n' | test_log
post_case post-redacts-overlap 200 '{"check_run_url":"u"}' "${OIDC[@]}" A_KEY=abcdefgh B_SECRET=abcdefghSECRETTAIL \
  PK_KEY=$'-----BEGIN-----\nQQQQQQQQQQQQQQQQ\n-----END-----'
assert "post-redacts-overlap: longest first, each line" jq -e '.log_tail == "x *** y\nkey line: ***\n"' "$WORK/shipyard-body"
# A secret that crosses the cut is redacted before the cut, so no part of it goes.
{ head -c 65530 /dev/zero | tr '\0' a; printf 'sk_live_9876543210zz\n'; } | test_log
post_case post-redacts-edge 200 '{"check_run_url":"u"}' "${OIDC[@]}" STRIPE_SECRET_KEY=sk_live_9876543210zz
assert "post-redacts-edge: nothing of the secret" jq -e '(.log_tail | contains("98765") | not) and (.log_tail | endswith("***\n"))' "$WORK/shipyard-body"
# A secret cut at the window's start is dropped with it, however many bytes a character takes.
{ printf 'start sk_live_9876543210zz'; head -c 2061 /dev/zero | tr '\0' b; for _ in $(seq 43000); do printf '\342\234\223'; done; printf '\n'; } | test_log
post_case post-redacts-window 200 '{"check_run_url":"u"}' "${OIDC[@]}" STRIPE_SECRET_KEY=sk_live_9876543210zz
assert "post-redacts-window: nothing of a secret the window cut" jq -e '.log_tail | contains("543210") | not' "$WORK/shipyard-body"
# A window that starts inside a secret's first character drops what is left of it.
# The rest is three-byte characters, so the window holds fewer than are kept.
{ printf 'start \360\237\224\221abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzb'
  for _ in $(seq 43663); do printf '\342\234\223'; done; printf '\n'; } | test_log
post_case post-redacts-split-char 200 '{"check_run_url":"u"}' "${OIDC[@]}" X_SECRET=$'\xf0\x9f\x94\x91abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz'
assert "post-redacts-split-char: nothing of the secret" jq -e '.log_tail | contains("z") | not' "$WORK/shipyard-body"
# A line of a multi-line secret that is only blanks is not a secret.
printf 'a        b\n' | test_log
post_case post-redacts-blank 200 '{"check_run_url":"u"}' "${OIDC[@]}" X_CREDENTIALS=$'{\n        \n"k":"v"}'
assert "post-redacts-blank: blanks survive" jq -e '.log_tail == "a        b\n"' "$WORK/shipyard-body"
# An indented secret line goes as printed, though it is short once trimmed.
printf 'got     pass12\n' | test_log
post_case post-redacts-indented 200 '{"check_run_url":"u"}' "${OIDC[@]}" X_SECRET=$'first-line-long\n    pass12'
assert "post-redacts-indented: redacted with its indent" jq -e '.log_tail == "got ***\n"' "$WORK/shipyard-body"
test_log <"$WORK/post-test.log"
# A failing test's message and details lose the same secrets, and one the reader cut short.
cp "$WORK/state-post-check/results.json" "$WORK/results.keep"
jq '. + {tests: {total: 1, failed: 1, failures: [{name: "test_with_sk_live", message: "got sk_live_abcdef123456", details: ("at x\nsk_live_abcdef123456\n" + ("y" * 3970) + "end sk_live_abc")}]}}' \
  "$WORK/results.keep" >"$WORK/state-post-check/results.json"
post_case post-redacts-tests 200 '{"check_run_url":"u"}' "${OIDC[@]}" STRIPE_SECRET_KEY=sk_live_abcdef123456
assert "post-redacts-tests: in the message and details, and a cut end" \
  jq -e '.results.tests.failures[0] | .message == "got ***" and (.details | startswith("at x\n***\n") and endswith("end ***")) and .name == "test_with_sk_live"' "$WORK/shipyard-body"
cp "$WORK/results.keep" "$WORK/state-post-check/results.json"

# Only the end of a long test log goes, and a results file too large to send is left out.
seq 1 200000 | test_log
cp "$WORK/state-post-check/results.json" "$WORK/results.keep"
# A file, not an argument: Linux caps one argument at 128 KiB.
head -c 960000 /dev/zero | tr '\0' x >"$WORK/pad"
jq --rawfile pad "$WORK/pad" '. + {pad: $pad}' "$WORK/results.keep" >"$WORK/state-post-check/results.json"
post_case post-bounded 200 '{"check_run_url":"u"}' "${OIDC[@]}"
assert "post-bounded: passes" [ "$rc" = 0 ]
assert "post-bounded: sends at most 64 KiB of log, its end" jq -e '(.log_tail | length) <= 65536 and (.log_tail | endswith("200000\n"))' "$WORK/shipyard-body"
assert "post-bounded: leaves the large results out but keeps the verdict" jq -e '.results == null and .outcome == "failed" and .failing_step == "run"' "$WORK/shipyard-body"
assert "post-bounded: the upload is under 1 MiB" [ "$(wc -c <"$WORK/shipyard-body")" -lt 1048576 ]
# A log of control bytes grows six times in JSON; with a results file near the
# limit, the upload still stays under 1 MiB.
head -c 65536 /dev/zero | tr '\0' '\033' | test_log
# A file, not an argument: Linux caps one argument at 128 KiB.
head -c 700000 /dev/zero | tr '\0' x >"$WORK/pad"
jq --rawfile pad "$WORK/pad" '. + {pad: $pad}' "$WORK/results.keep" >"$WORK/state-post-check/results.json"
post_case post-escaped 200 '{"check_run_url":"u"}' "${OIDC[@]}"
assert "post-escaped: the upload is under 1 MiB" [ "$(wc -c <"$WORK/shipyard-body")" -lt 1048576 ]
assert "post-escaped: keeps the verdict" jq -e '.outcome == "failed" and .results == null' "$WORK/shipyard-body"
cp "$WORK/results.keep" "$WORK/state-post-check/results.json"
test_log <"$WORK/post-test.log"

SUB='post' STATE_OF=post-off-check run_case post-off "${OIDC[@]}"
assert "post-off: does nothing without post-results" bash -c '[ "$1" = 0 ] && [ -z "$2" ]' _ "$rc" "$out"
# Output a left-running process writes after the test ends is not what post reads.
expect_ok post-late-check "$L" "$STACK" INPUT_POST_RESULTS=true INPUT_RUN='(sleep 7; echo late) & echo started'
env -i PATH="$PATH" HOME="$HOME" RUNNER_TEMP="$WORK" RYSTIC_ACTION_STATE="$WORK/state-post-late-check" \
  bash "$SCRIPT" test >/dev/null 2>&1
SUB='report' STATE_OF=post-late-check run_case post-late-report "${OK_STEPS[@]}" OUTCOME_RUN=success
sleep 3
printf 200 >"$WORK/shipyard-status"; printf '{}' >"$WORK/shipyard-answer"; rm -f "$WORK/shipyard-body"
SUB='post' STATE_OF=post-late-check run_case post-late "${OIDC[@]}"
assert "post-late: the log ends where the test did" jq -e '.log_tail == "started\n"' "$WORK/shipyard-body"
# With no FIFO to be had, the test runs as without post-results. A read-only
# directory stops no root, so the case needs another user.
if [ "$(id -u)" != 0 ]; then
  expect_ok post-nofifo-check "$L" "$STACK" INPUT_POST_RESULTS=true INPUT_RUN='echo ran; exit 3'
  mkdir -p "$WORK/state-post-nofifo-check/test.fifo/x"
  chmod 500 "$WORK/state-post-nofifo-check/test.fifo"
  SUB='test' STATE_OF=post-nofifo-check run_case post-nofifo INPUT_RUN=
  chmod 700 "$WORK/state-post-nofifo-check/test.fifo"
  assert "post-nofifo: the test ran, with its status" bash -c '[ "$1" = 3 ] && grep -qx ran <<<"$2"' _ "$rc" "$out"
  assert "post-nofifo: warns" grep -qF 'no FIFO could be made' <<<"$out"
fi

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
