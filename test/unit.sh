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
# A prerelease build's version passes; one a character off is refused as any other.
PRE_V=0.0.0-dev.202611222142.g24d20b7446ab
expect_ok rystic-version-prerelease "$L" "$STACK" INPUT_RYSTIC_VERSION=$PRE_V
for v in 0.0.0-dev.20261122214.g24d20b7446ab 0.0.0-dev.202611222142.g24D20b7446ab 0.0.0-dev.202611222142.g24d20b7446a \
  0.0.0-dev.202611222142.24d20b7446ab 1.0.0-dev.202611222142.g24d20b7446ab "$PRE_V; rm -rf /" "$PRE_V"$'\n' 0.0.0-dev latest-dev; do
  expect_fail "rystic-version-prerelease-malformed $v" 'rystic-version must be a version such as 0.0.41, or latest; not ' "$L" "$STACK" INPUT_RYSTIC_VERSION="$v"
done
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
# A prerelease build is newer than every release rystic compose needs.
expect_ok rystic-compose-cli-prerelease "$T" "$APP" INPUT_RYSTIC_VERSION=$PRE_V
expect_fail rystic-compose-strict 'strict applies to a stack-file' "$T" "$APP" INPUT_STRICT=true
# A file input wins over the rystic.yaml beside it.
expect_ok stack-file-beside-rystic-yaml "$T" "$APP" INPUT_STACK_FILE=rystic.yaml
assert "stack-file-beside-rystic-yaml: keeps the stack mode" grep -qx stack "$WORK/state-stack-file-beside-rystic-yaml/vars/mode"

# --- the run frequency: rystic.yaml's runs key ----------------------------------
# runs_yaml DIR LINE: a rystic.yaml in DIR with LINE at its top level.
runs_yaml() { mkdir -p "$1" && printf 'version: 1\n%s\nservices: {}\n' "$2" >"$1/rystic.yaml"; }
# runs_case NAME DIR EVENT TIME VAR=VALUE...: check for a run started by EVENT
# at TIME UTC (HH, or HH:MM) in DIR, with a step output file of its own.
runs_case() {
  local name=$1 dir=$2 event=$3 time=$4
  shift 4
  [[ $time == *:* ]] || time=$time:00
  rm -f "$WORK/output-$name"
  run_case "$name" "$T" INPUT_WORKING_DIRECTORY="$dir" GITHUB_EVENT_NAME="$event" RYSTIC_ACTION_UTC_TIME="$time" \
    GITHUB_OUTPUT="$WORK/output-$name" "$@"
}
# step_agrees WANT NAME DIR EVENT TIME VAR=VALUE...: the check sub-action's
# runs step, on the same inputs, says skip=WANT.
step_agrees() {
  local want=$1 name=$2
  shift 2
  SUB=runs runs_case "$name-step" "$@"
  if [ "$rc" = 0 ] && [ "$(cat "$WORK/output-$name-step" 2>/dev/null)" = "skip=$want" ]; then
    pass "$name: the runs step agrees"
  else fail "$name: the runs step said exit $rc, $(cat "$WORK/output-$name-step" 2>/dev/null), not skip=$want: $out"; fi
}
# expect_runs NAME DIR EVENT TIME VAR=VALUE...: the run goes on, with no skip
# output, and the runs step agrees.
expect_runs() {
  runs_case "$@"
  if [ "$rc" = 0 ] && grep -qF 'inputs ok' <<<"$out" && ! grep -qx 'skip=true' "$WORK/output-$1" 2>/dev/null; then
    pass "$1: runs"
  else fail "$1: want a run, got exit $rc: $out"; fi
  step_agrees false "$@"
}
# expect_skips NAME DIR EVENT TIME VAR=VALUE...: the run ends at check, passing,
# saying so, with skip=true, and saving no state for a later step; the runs
# step agrees.
expect_skips() {
  runs_case "$@"
  if [ "$rc" = 0 ] && grep -qx 'skip=true' "$WORK/output-$1" 2>/dev/null && grep -qF '::notice title=rystic-action::' <<<"$out" &&
    ! grep -qF 'inputs ok' <<<"$out" && [ ! -e "$WORK/state-$1/vars/mode" ]; then
    pass "$1: skips"
  else fail "$1: want a skip, got exit $rc: $out"; fi
  step_agrees true "$@"
}
R=$WORK/runs
runs_yaml "$R/none" '# runs: nightly'
runs_yaml "$R/every-pr" 'runs: every_pr'
runs_yaml "$R/six" 'runs: every_6_hours'
runs_yaml "$R/nightly" 'runs: nightly'
runs_yaml "$R/quoted" 'runs: "nightly"   # once a day'
runs_yaml "$R/single" "runs: 'every_6_hours'"
runs_yaml "$R/null" 'runs: null'
runs_yaml "$R/typo" 'runs: nighlty'
runs_yaml "$R/nested" $'gateway:\n  runs: nightly'
# No key, or a null one, is every PR: what an install had before the key.
for d in none null nested; do
  expect_runs "runs-$d-pull-request" "$R/$d" pull_request 13
  expect_runs "runs-$d-push" "$R/$d" push 13
  expect_skips "runs-$d-schedule" "$R/$d" schedule 7
done
expect_runs runs-every-pr-pull-request "$R/every-pr" pull_request 7
expect_runs runs-every-pr-pull-request-target "$R/every-pr" pull_request_target 7
expect_runs runs-every-pr-push "$R/every-pr" push 7
expect_skips runs-every-pr-schedule "$R/every-pr" schedule 7
for h in 00 06 13 18 23; do expect_runs "runs-six-schedule-$h" "$R/six" schedule $h; done
expect_runs runs-single-schedule "$R/single" schedule 1
expect_skips runs-six-pull-request "$R/six" pull_request 7
expect_skips runs-six-push "$R/six" push 7
# Nightly runs the tick that starts from 06:00 to 11:59 UTC.
for h in 06 07 11; do expect_runs "runs-nightly-schedule-$h" "$R/nightly" schedule $h; done
for h in 00 05 12 18 23; do expect_skips "runs-nightly-schedule-$h" "$R/nightly" schedule $h; done
expect_runs runs-quoted-schedule "$R/quoted" schedule 9
expect_skips runs-quoted-schedule-noon "$R/quoted" schedule 12
expect_skips runs-nightly-pull-request "$R/nightly" pull_request 7
expect_skips runs-nightly-push "$R/nightly" push 7
# Started by hand, or by anything else, it runs whatever the setting.
expect_runs runs-nightly-dispatch "$R/nightly" workflow_dispatch 13
expect_runs runs-six-dispatch "$R/six" workflow_dispatch 13
# A skip needs no credential: a fork's pull request gets none.
expect_skips runs-nightly-pull-request-no-credential "$R/nightly" pull_request 7 INPUT_TOKEN=
assert "runs-nightly-pull-request-no-credential: names the setting and the trigger" grep -qF 'runs: nightly' <<<"$out"
# The summary says why, for the job's page.
runs_case runs-nightly-summary "$R/nightly" push 7 GITHUB_STEP_SUMMARY="$WORK/summary-runs"
assert "runs-nightly-summary: the job summary says it skipped" grep -qF 'skipped' "$WORK/summary-runs"
expect_fail runs-typo 'runs: nighlty is not one of every_pr, every_6_hours or nightly' "$T" INPUT_WORKING_DIRECTORY="$R/typo" GITHUB_EVENT_NAME=pull_request
# The stack-file holds the key when it is set.
mkdir -p "$R/stack" && touch "$R/stack/rystic.yaml"
runs_yaml "$R/stack/sub" 'runs: nightly'
expect_skips runs-stack-file "$R/stack" pull_request 7 INPUT_STACK_FILE=sub/rystic.yaml
# A compose-file run reads no runs key, even from a rystic.yaml beside it.
mkdir -p "$R/compose" && touch "$R/compose/compose.yaml"
expect_runs runs-compose-file "$R/compose" pull_request 7 INPUT_COMPOSE_FILE=compose.yaml
runs_yaml "$R/compose-beside" 'runs: nightly' && touch "$R/compose-beside/compose.yaml"
expect_runs runs-compose-beside-rystic-yaml "$R/compose-beside" pull_request 7 INPUT_COMPOSE_FILE=compose.yaml
# YAML's other ways of writing the key are read, or refused naming runs; never every PR unsaid.
printf '\357\273\277runs: every_6_hours\nversion: 1\nservices: {}\n' >"$WORK/bom.yaml" && mkdir -p "$R/bom" && mv "$WORK/bom.yaml" "$R/bom/rystic.yaml"
expect_skips runs-bom-pull-request "$R/bom" pull_request 7
for v in Null NULL '~'; do runs_yaml "$R/null-$v" "runs: $v"; expect_runs "runs-null-$v-pull-request" "$R/null-$v" pull_request 7; done
runs_yaml "$R/next-line" $'runs:\n  nightly'
expect_fail runs-next-line 'write runs: and its value on one line' "$T" INPUT_WORKING_DIRECTORY="$R/next-line" GITHUB_EVENT_NAME=pull_request
runs_yaml "$R/list" $'runs:\n- nightly'
expect_fail runs-list 'write runs: and its value on one line' "$T" INPUT_WORKING_DIRECTORY="$R/list" GITHUB_EVENT_NAME=pull_request
runs_yaml "$R/block" $'runs: >-\n  nightly'
expect_fail runs-block-scalar 'runs: >- is not one of every_pr, every_6_hours or nightly' "$T" INPUT_WORKING_DIRECTORY="$R/block" GITHUB_EVENT_NAME=pull_request
runs_yaml "$R/empty" 'runs: ""'
expect_fail runs-empty-string 'runs:  is not one of' "$T" INPUT_WORKING_DIRECTORY="$R/empty" GITHUB_EVENT_NAME=pull_request
# check reads its own working-directory, never one an earlier use in the job saved.
mkdir -p "$WORK/state-runs-stale-workdir/vars" && printf '%s' "$R/none" >"$WORK/state-runs-stale-workdir/vars/workdir"
STATE_OF=runs-stale-workdir expect_skips runs-stale-workdir "$R/six" pull_request 7
# Nightly runs the tick the schedule set from 06:00 to 11:59 UTC, however late it starts.
EV=$WORK/runs-events && mkdir -p "$EV"
for c in '58 5,11,17,23 * * *' '17 */6 * * *' '23 2,8,14,20 * * *' '0 3-23/6 * * *' '0 0/6 * * *'; do
  jq -n --arg c "$c" '{schedule: $c}' >"$EV/${c//[^0-9a-z]/_}.json"
done
ev() { printf 'GITHUB_EVENT_PATH=%s/%s.json' "$EV" "${1//[^0-9a-z]/_}"; }
expect_skips runs-cron-late-0558 "$R/nightly" schedule 06:03 "$(ev '58 5,11,17,23 * * *')"
expect_runs runs-cron-1158 "$R/nightly" schedule 11:59 "$(ev '58 5,11,17,23 * * *')"
expect_runs runs-cron-late-1158 "$R/nightly" schedule 12:40 "$(ev '58 5,11,17,23 * * *')"
expect_skips runs-cron-1758 "$R/nightly" schedule 18:01 "$(ev '58 5,11,17,23 * * *')"
expect_runs runs-cron-step-0617 "$R/nightly" schedule 06:20 "$(ev '17 */6 * * *')"
expect_skips runs-cron-step-0017-late "$R/nightly" schedule 06:10 "$(ev '17 */6 * * *')"
expect_runs runs-cron-step-late "$R/nightly" schedule 12:10 "$(ev '17 */6 * * *')"
expect_runs runs-cron-list-0823 "$R/nightly" schedule 08:30 "$(ev '23 2,8,14,20 * * *')"
expect_skips runs-cron-list-0223-late "$R/nightly" schedule 08:10 "$(ev '23 2,8,14,20 * * *')"
expect_skips runs-cron-list-2023-wrap "$R/nightly" schedule 01:00 "$(ev '23 2,8,14,20 * * *')"
expect_runs runs-cron-range-0900 "$R/nightly" schedule 10:00 "$(ev '0 3-23/6 * * *')"
expect_runs runs-cron-zero-step "$R/nightly" schedule 06:00 "$(ev '0 0/6 * * *')"

# The check sub-action's runs step: check's decision as skip=true or skip=false,
# with no other input, no notice or summary of its own, and no inputs saved.
# decide_case NAME WANT DIR EVENT TIME VAR=VALUE...
decide_case() {
  local name=$1 want=$2
  shift 2
  rm -f "$WORK/summary-$name"
  SUB=runs runs_case "$name" "$@" INPUT_RUN= INPUT_STRICT= INPUT_WAIT_TIMEOUT= GITHUB_STEP_SUMMARY="$WORK/summary-$name"
  if [ "$rc" = 0 ] && [ "$(cat "$WORK/output-$name" 2>/dev/null)" = "skip=$want" ] && ! grep -qF '::notice' <<<"$out" &&
    [ ! -s "$WORK/summary-$name" ] && [ ! -e "$WORK/state-$name/vars/mode" ] && [ ! -e "$WORK/state-$name/vars/workdir" ]; then
    pass "$name: skip=$want"
  else fail "$name: want skip=$want alone, got exit $rc, output $(cat "$WORK/output-$name" 2>/dev/null): $out"; fi
}
decide_case runs-step-none-pull-request false "$R/none" pull_request 13
decide_case runs-step-none-schedule true "$R/none" schedule 7
decide_case runs-step-six-push true "$R/six" push 7
decide_case runs-step-six-schedule false "$R/six" schedule 13
decide_case runs-step-nightly-late-tick true "$R/nightly" schedule 06:03 "$(ev '58 5,11,17,23 * * *')"
decide_case runs-step-nightly-tick false "$R/nightly" schedule 12:40 "$(ev '58 5,11,17,23 * * *')"
decide_case runs-step-nightly-dispatch false "$R/nightly" workflow_dispatch 13
decide_case runs-step-stack-file true "$R/stack" pull_request 7 INPUT_STACK_FILE=sub/rystic.yaml
decide_case runs-step-compose-file false "$R/compose-beside" pull_request 7 INPUT_COMPOSE_FILE=compose.yaml
# It reads its own working-directory, never one an earlier use in the job saved.
mkdir -p "$WORK/state-runs-step-stale/vars" && printf '%s' "$R/none" >"$WORK/state-runs-step-stale/vars/workdir"
SUB=runs STATE_OF=runs-step-stale runs_case runs-step-stale "$R/six" pull_request 7
assert "runs-step-stale: skips for its own rystic.yaml" grep -qx 'skip=true' "$WORK/output-runs-step-stale"
# A cron with no tick hour reads the clock: the job's first decision keeps the
# time it read, so the action's later check decides as the runs step did.
jq -n '{schedule: "*/30 */6 * * *"}' >"$EV/half-hourly.json"
for pair in 05:58/06:01 11:58/12:01; do
  a=${pair%/*} b=${pair#*/}
  SUB=runs runs_case "runs-step-clock-$a" "$R/nightly" schedule "$a" GITHUB_EVENT_PATH="$EV/half-hourly.json"
  first=$(cat "$WORK/output-runs-step-clock-$a" 2>/dev/null)
  STATE_OF="runs-step-clock-$a" runs_case "runs-step-clock-$b" "$R/nightly" schedule "$b" GITHUB_EVENT_PATH="$EV/half-hourly.json"
  if grep -qx 'skip=true' "$WORK/output-runs-step-clock-$b" 2>/dev/null; then later=skip=true; else later=skip=false; fi
  if [ "$rc" = 0 ] && [ "$first" = "$later" ]; then pass "runs-step-clock-$pair: the action decides as the runs step did ($first)"
  else fail "runs-step-clock-$pair: the runs step said $first at $a, the action $later at $b, exit $rc: $out"; fi
done
# The kept time lasts the whole job, past a check that goes ahead and resets
# the state, and only that job: another run's time is never read.
HH="GITHUB_EVENT_PATH=$EV/half-hourly.json"
SUB=runs runs_case runs-job-clock "$R/nightly" schedule 11:58 "$HH" GITHUB_RUN_ID=7 GITHUB_RUN_ATTEMPT=1
STATE_OF=runs-job-clock runs_case runs-job-clock-first "$R/nightly" schedule 12:01 "$HH" GITHUB_RUN_ID=7 GITHUB_RUN_ATTEMPT=1
STATE_OF=runs-job-clock runs_case runs-job-clock-second "$R/nightly" schedule 12:20 "$HH" GITHUB_RUN_ID=7 GITHUB_RUN_ATTEMPT=1
if [ "$rc" = 0 ] && grep -qF 'inputs ok' <<<"$out"; then pass "runs-job-clock: a second use in the job decides as the first"
else fail "runs-job-clock: a second use at 12:20 did not run as the runs step at 11:58 said: $out"; fi
STATE_OF=runs-job-clock runs_case runs-job-clock-next-run "$R/nightly" schedule 13:00 "$HH" GITHUB_RUN_ID=8 GITHUB_RUN_ATTEMPT=1
if grep -qx 'skip=true' "$WORK/output-runs-job-clock-next-run" 2>/dev/null; then pass "runs-job-clock: another run reads its own clock"
else fail "runs-job-clock: a run at 13:00 read another run's 11:58: $out"; fi
SUB=runs expect_fail runs-step-typo 'runs: nighlty is not one of every_pr, every_6_hours or nightly' INPUT_WORKING_DIRECTORY="$R/typo" GITHUB_EVENT_NAME=pull_request
SUB=runs expect_fail runs-step-no-directory 'working-directory /nonexistent: no such directory' INPUT_WORKING_DIRECTORY=/nonexistent

# A rystic that records how it was called, in place of the CLI.
mkdir -p "$WORK/fakecompose"
printf '%s\n' '#!/usr/bin/env bash' \
  'echo "$*" >>"$FAKE_OUT/rystic-args"' \
  'echo "pwd=$PWD project=${COMPOSE_PROJECT_NAME:-unset} license=${RYSTIC_LICENSE:-unset} token=${RYSTIC_TOKEN:-unset}" >>"$FAKE_OUT/rystic-env"' \
  'echo "cache=${ACTIONS_RUNTIME_TOKEN:-unset} url=${ACTIONS_RESULTS_URL:-unset} other=${OTHER_VAR:-unset}" >>"$FAKE_OUT/rystic-cache-env"' \
  '[[ " $* " != *" up "* ]] || echo "read=${RYSTIC_BUILD_CACHE:-unset}" >>"$FAKE_OUT/rystic-up-read"' \
  'case " $* " in' \
  '  *" up "*) [ -z "${FAKE_UP_EXIT:-}" ] || { echo "resend is detected but not in rystic.yaml, and this stack cannot refuse every call to it (it has no gateway, or its gateway sets egress: open)" >&2; exit "$FAKE_UP_EXIT"; }; mkdir -p .rystic && printf "%s" "${FAKE_OVERLAY:-}" >.rystic/docker-compose.yaml ;;' \
  '  *" down "*) [ -z "${FAKE_RESULTS+x}" ] || printf "%s" "$FAKE_RESULTS" >.rystic/results.json ;;' \
  '  *" build "*) if [ "${RYSTIC_BUILD_CACHE:-}" = read ]; then printf "%s" "${FAKE_CHECK_OUT-$FAKE_CACHED_OUT}"; exit "${FAKE_CHECK_EXIT:-0}"; fi; echo "docker_config=${DOCKER_CONFIG:-unset}" >>"$FAKE_OUT/rystic-build-env"; cp "$DOCKER_CONFIG/config.json" "$FAKE_OUT/rystic-build-config" 2>/dev/null || true; cat .rystic/docker-compose.yaml >"$FAKE_OUT/rystic-build-overlay"; [ -z "${FAKE_BUILD_EXIT:-}" ] || exit "$FAKE_BUILD_EXIT" ;;' \
  '  *" logs "*) echo "a service log line" ;;' \
  '  *" ps "*) echo "NAME STATUS" ;;' \
  '  " help --json compose ") [ -z "${FAKE_HELP_EXIT:-}" ] || exit "$FAKE_HELP_EXIT"; [ -z "${FAKE_SUMMARY:-}" ] && a="up|run" || a="up|run | summary [--seconds n] [results file] | wait"; printf "{\"data\":{\"commands\":[{\"name\":\"compose\",\"args\":\"%s\"}]}}" "$a" ;;' \
  '  " compose summary "*) [ -z "${FAKE_SUMMARY_EXIT:-}" ] || { echo partial; exit "$FAKE_SUMMARY_EXIT"; }; [ -z "${FAKE_SUMMARY_EMPTY:-}" ] || exit 0; echo "### rendered by the CLI"; echo "pwd=$PWD" ;;' \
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
# Unset, wait-timeout is 300 s everywhere it is read: Shipyard's setup waits the same.
expect_ok rystic-compose-up-default-state "$T" "$APP" INPUT_WAIT_TIMEOUT= GITHUB_RUN_ID=42 GITHUB_JOB=test GITHUB_RUN_ATTEMPT=1
assert "rystic-compose-up-default: check saves 300 for up and wait" [ "$(cat "$WORK/state-rystic-compose-up-default-state/vars/INPUT_WAIT_TIMEOUT")" = 300 ]
rm -f "$WORK/rc/rystic-args"
STATE_OF=rystic-compose-up-default-state SUB='up' run_case rystic-compose-up-default "$T" INPUT_WAIT_TIMEOUT= "$FC" "$RC_OUT"
assert "rystic-compose-up-default: passes" [ "$rc" = 0 ]
assert "rystic-compose-up-default: waits 300 s" grep -qx 'compose --frozen up -d --build --wait-timeout 300' "$WORK/rc/rystic-args"
assert "action.yml: wait-timeout defaults to 300" bash -c 'grep -A3 "^  wait-timeout:" "$1/action.yml" | grep -qx "    default: '"'300'"'"' _ "$ROOT"
assert "README: wait-timeout defaults to 300" grep -qF '| `wait-timeout` | no | `300` |' "$ROOT/README.md"
assert "rystic-action.sh: wait-timeout defaults to 300" grep -qx 'WAIT_TIMEOUT_DEFAULT=300' "$ROOT/scripts/rystic-action.sh"
assert "rystic-compose-up: no build cache without the cache step" grep -qx 'cache=unset url=unset other=unset' "$WORK/rc/rystic-cache-env"
# The cache step's token and URLs reach rystic compose up on a hosted runner alone, and nothing else in the file does.
CACHE_ENV=$WORK/state-rystic-compose-up-state/vars/build_cache_env
printf '%s\n' ACTIONS_RUNTIME_TOKEN=tok ACTIONS_RESULTS_URL=https://results.example/?a= OTHER_VAR=x >"$CACHE_ENV"
rm -f "$WORK/rc/"*
STATE_OF=rystic-compose-up-state SUB='up' run_case rystic-compose-up-cache "$T" "$FC" "$RC_OUT" RUNNER_ENVIRONMENT=github-hosted
assert "rystic-compose-up-cache: passes" [ "$rc" = 0 ]
assert "rystic-compose-up-cache: up gets the cache's token and URL, nothing else" grep -qxF 'cache=tok url=https://results.example/?a= other=unset' "$WORK/rc/rystic-cache-env"
assert "rystic-compose-up-cache: the file goes once read" [ ! -e "$CACHE_ENV" ]
assert "rystic-compose-up-cache: up reads the cache and leaves the save for later" grep -qx 'read=read' "$WORK/rc/rystic-up-read"
printf '%s\n' ACTIONS_RUNTIME_TOKEN=tok ACTIONS_RESULTS_URL=https://results.example/ >"$CACHE_ENV"
rm -f "$WORK/rc/"*
STATE_OF=rystic-compose-up-state SUB='up' run_case rystic-compose-up-self-hosted "$T" "$FC" "$RC_OUT" RUNNER_ENVIRONMENT=self-hosted
assert "rystic-compose-up-self-hosted: passes" [ "$rc" = 0 ]
assert "rystic-compose-up-self-hosted: builds with no cache" grep -qx 'cache=unset url=unset other=unset' "$WORK/rc/rystic-cache-env"
assert "rystic-compose-up-self-hosted: the file goes" [ ! -e "$CACHE_ENV" ]
# A stack-file or compose-file up builds with no cache, and still deletes the file.
mkdir -p "$WORK/fakeenv"
printf '%s\n' '#!/usr/bin/env bash' 'env >"$FAKE_DOCKER_OUT/up-full-env"' 'echo "{\"data\":{\"project\":\"p\",\"instances\":[]}}"' >"$WORK/fakeenv/rystic"
chmod +x "$WORK/fakeenv/rystic"
printf '%s\n' ACTIONS_RUNTIME_TOKEN=tok >"$WORK/state-login-token-state/vars/build_cache_env"
STATE_OF=login-token-state SUB='up' run_case up-stack-cache-file INPUT_TOKEN="$FAKE_TOKEN" PATH="$WORK/fakeenv:$PATH" FAKE_DOCKER_OUT="$WORK" RUNNER_ENVIRONMENT=github-hosted BUILD_CACHE_LINES=x
assert "up-stack-cache-file: passes" [ "$rc" = 0 ]
assert "up-stack-cache-file: the file goes" [ ! -e "$WORK/state-login-token-state/vars/build_cache_env" ]
assert "up-stack-cache-file: rystic up gets no token, even with the job's BUILD_CACHE_LINES" bash -c '! grep -qE "^(ACTIONS_RUNTIME_TOKEN|BUILD_CACHE_LINES)=" "$1"' _ "$WORK/up-full-env"
printf '%s\n' ACTIONS_RUNTIME_TOKEN=tok >"$WORK/state-compose-only/vars/build_cache_env"
STATE_OF=compose-only SUB='up' run_case up-compose-cache-file INPUT_LICENSE="$FAKE_LICENSE" PATH="$WORK/fakebin:$PATH" FAKE_DOCKER_OUT="$WORK" RUNNER_ENVIRONMENT=github-hosted
assert "up-compose-cache-file: passes" [ "$rc" = 0 ]
assert "up-compose-cache-file: the file goes" [ ! -e "$WORK/state-compose-only/vars/build_cache_env" ]
# down deletes a file up never read.
printf '%s\n' ACTIONS_RUNTIME_TOKEN=tok >"$CACHE_ENV"
SUB='down' STATE_OF=rystic-compose-up-state run_case rystic-compose-down-cache-file "$FC" "$RC_OUT"
assert "rystic-compose-down-cache-file: the file goes" [ ! -e "$CACHE_ENV" ]
rm -f "$WORK/rc/"*
# cache saves the build cache an up only read, with rystic compose build on
# up's overlay and a private Docker config holding the runner's logins, and
# deletes the token file in every case; a failed save is a warning.
RC_OVERLAY=$WORK/app/.rystic/docker-compose.yaml
# A build that saves nothing, as plain progress shows it: every step from the cache.
FAKE_CACHED_OUT=$'#1 [internal] load build definition\n#1 DONE 0.0s\n#7 [web base 1/3] FROM docker.io/library/node:22\n#7 DONE 0.0s\n#8 [web base 2/3] COPY package.json ./\n#8 CACHED\n#9 [web 3/3] RUN npm ci\n#9 CACHED\n#10 [web] exporting to image\n#10 DONE 1.2s\n'
READ_ONLY=$'services:\n  web:\n    build:\n      cache_from:\n      - type=gha,scope=rystic-web\n'
SAVING="$READ_ONLY"$'      cache_to:\n      - type=gha,mode=max,scope=rystic-web,ignore-error=true\n'
# cache_up NAME OVERLAY VAR=VALUE...: an up on a hosted runner with the cache's token, writing OVERLAY.
cache_up() {
  local name=$1 overlay=$2
  shift 2
  printf '%s\n' ACTIONS_RUNTIME_TOKEN=tok ACTIONS_RESULTS_URL=https://results.example/ >"$CACHE_ENV"
  STATE_OF=rystic-compose-up-state SUB='up' run_case "$name-up" "$T" "$FC" "$RC_OUT" RUNNER_ENVIRONMENT=github-hosted FAKE_OVERLAY="$overlay" "$@"
  [ "$rc" = 0 ] || fail "$name-up: exit $rc: $out"
}
# cache_run NAME VAR=VALUE...: the cache step, with the token saved again.
cache_run() {
  local name=$1
  shift
  printf '%s\n' ACTIONS_RUNTIME_TOKEN=tok ACTIONS_RESULTS_URL=https://results.example/ >"$CACHE_ENV"
  rm -f "$WORK/rc/"*
  SUB='cache' STATE_OF=rystic-compose-up-state run_case "$name" "$FC" "$RC_OUT" RUNNER_ENVIRONMENT=github-hosted FAKE_CACHED_OUT="$FAKE_CACHED_OUT" "$@"
}
cache_up cache-saves "$READ_ONLY"
# A command in run that rewrites the overlay, with no token, leaves no cache in it.
printf 'services: {}\n' >"$RC_OVERLAY"
mkdir -p "$WORK/runner-docker"
printf '%s\n' '{"auths":{"ghcr.io":{"auth":"eA=="},"registry.rystic.ai":{"auth":"eQ=="}},"credsStore":"desktop","currentContext":"desktop-linux"}' >"$WORK/runner-docker/config.json"
cache_run cache-saves DOCKER_CONFIG="$WORK/runner-docker"
assert "cache-saves: passes" [ "$rc" = 0 ]
assert "cache-saves: checks with a build that saves nothing, then saves" \
  cmp -s "$WORK/rc/rystic-args" <(printf '%s\n' 'compose --progress plain build' 'compose build')
assert "cache-saves: in the working directory, under the run's own project" grep -qF "pwd=$WORK/app project=rystic-42-test-1 " "$WORK/rc/rystic-env"
assert "cache-saves: with the cache's token and URL" grep -qxF 'cache=tok url=https://results.example/ other=unset' "$WORK/rc/rystic-cache-env"
assert "cache-saves: on up's overlay" cmp -s "$WORK/rc/rystic-build-overlay" <(printf '%s' "$READ_ONLY")
assert "cache-saves: with the action's own Docker config" grep -qxF "docker_config=$WORK/state-rystic-compose-up-state/docker-config" "$WORK/rc/rystic-build-env"
assert "cache-saves: holding the runner's logins but Rystic's, and no credential store" \
  jq -e '(.auths | keys == ["ghcr.io"]) and .credsStore == null and .currentContext == null' "$WORK/rc/rystic-build-config"
assert "cache-saves: the config goes after" [ ! -e "$WORK/state-rystic-compose-up-state/docker-config" ]
assert "cache-saves: says how long it took" grep -qE '^rystic-action: saved the build cache in [0-9]+ s$' <<<"$out"
assert "cache-saves: the file goes" [ ! -e "$CACHE_ENV" ]
# A step that ran again took in a file start or run wrote: nothing is saved.
cache_run cache-changed FAKE_CHECK_OUT=$'#8 [web base 2/3] COPY package.json ./\n#8 CACHED\n#9 [web 3/3] RUN npm ci\n#9 DONE 12.0s\n'
assert "cache-changed: passes" [ "$rc" = 0 ]
assert "cache-changed: saves nothing" grep -qx 'compose --progress plain build' "$WORK/rc/rystic-args"
assert "cache-changed: says why" grep -qF 'rystic-action: the build cache was not saved: a file start or run wrote changed what your images build from' <<<"$out"
assert "cache-changed: names the step that ran again, and no other" bash -c 'grep -qxF "  [web 3/3] RUN npm ci" <<<"$1" && ! grep -qF "COPY package.json" <<<"$1"' _ "$out"
cache_run cache-changed-two FAKE_CHECK_OUT=$'#9 [web 3/3] RUN npm ci\n#9 DONE 12.0s\n#8 [web base 2/3] COPY package.json ./\n#8 DONE 0.1s\n'
assert "cache-changed-two: names both steps, indented and in order" \
  bash -c 'grep -A2 "these steps ran again" <<<"$1" | tail -n 2 | cmp -s - <(printf "%s\n" "  [web 3/3] RUN npm ci" "  [web base 2/3] COPY package.json ./")' _ "$out"
# One service builds with no name in its steps; ADD of a URL checks it again
# in a vertex of its own beside the cached one.
cache_run cache-one-service FAKE_CHECK_OUT=$'#5 [2/3] COPY a.txt /a\n#5 CACHED\n#6 [3/3] RUN make\n#6 CACHED\n'
assert "cache-one-service: saves" grep -qx 'compose build' "$WORK/rc/rystic-args"
cache_run cache-add-url FAKE_CHECK_OUT=$'#10 [web 2/3] ADD https://example.com/a /a\n#10 DONE 0.5s\n#11 [web 2/3] ADD https://example.com/a /a\n#11 CACHED\n'
assert "cache-add-url: saves" grep -qx 'compose build' "$WORK/rc/rystic-args"
cache_run cache-add-url-changed FAKE_CHECK_OUT=$'#10 [web 2/3] ADD https://example.com/a /a\n#10 DONE 0.5s\n#11 [web 2/3] ADD https://example.com/a /a\n#11 DONE 0.1s\n'
assert "cache-add-url-changed: saves nothing" bash -c '! grep -qx "compose build" "$1"' _ "$WORK/rc/rystic-args"
assert "cache-changed: the config goes" [ ! -e "$WORK/state-rystic-compose-up-state/docker-config" ]
# A log with no step it can read is not taken as unchanged.
cache_run cache-no-steps FAKE_CHECK_OUT=$'#1 [internal] load build definition\n#1 DONE 0.0s\n'
assert "cache-no-steps: saves nothing" grep -qx 'compose --progress plain build' "$WORK/rc/rystic-args"
assert "cache-no-steps: says so" grep -qF 'the build that checks it showed no COPY, ADD or RUN step' <<<"$out"
cache_run cache-check-fails FAKE_CHECK_EXIT=4
assert "cache-check-fails: passes" [ "$rc" = 0 ]
assert "cache-check-fails: saves nothing" grep -qx 'compose --progress plain build' "$WORK/rc/rystic-args"
assert "cache-check-fails: warns" grep -qF '::warning title=rystic-action::the build cache was not saved (rystic compose build exited 4)' <<<"$out"
assert "cache-check-fails: shows the build's own output" grep -qF '#9 [web 3/3] RUN npm ci' <<<"$out"
cache_run cache-fails FAKE_BUILD_EXIT=3
assert "cache-fails: passes" [ "$rc" = 0 ]
assert "cache-fails: warns" grep -qF '::warning title=rystic-action::the build cache was not saved (rystic compose build exited 3)' <<<"$out"
assert "cache-fails: the file goes" [ ! -e "$CACHE_ENV" ]
# Nothing to save: an up that saved the cache itself, as an older CLI's does,
# one with no cache, an up with no token, a self-hosted runner.
cache_up cache-up-saved "$SAVING"
assert "cache-up-saved: up keeps no overlay for cache" [ ! -e "$WORK/state-rystic-compose-up-state/up-overlay.yaml" ]
cache_run cache-up-saved
assert "cache-up-saved: passes" [ "$rc" = 0 ]
assert "cache-up-saved: builds nothing" [ ! -e "$WORK/rc/rystic-args" ]
assert "cache-up-saved: the file goes" [ ! -e "$CACHE_ENV" ]
cache_up cache-no-cache $'services:\n  web:\n    image: web\n'
assert "cache-no-cache: up keeps no overlay for cache" [ ! -e "$WORK/state-rystic-compose-up-state/up-overlay.yaml" ]
cache_run cache-no-cache
assert "cache-no-cache: passes" [ "$rc" = 0 ]
assert "cache-no-cache: builds nothing" [ ! -e "$WORK/rc/rystic-args" ]
rm -f "$CACHE_ENV"
STATE_OF=rystic-compose-up-state SUB='up' run_case cache-up-no-token-up "$T" "$FC" "$RC_OUT" RUNNER_ENVIRONMENT=github-hosted FAKE_OVERLAY="$READ_ONLY"
cache_run cache-up-no-token
assert "cache-up-no-token: passes" [ "$rc" = 0 ]
assert "cache-up-no-token: builds nothing" [ ! -e "$WORK/rc/rystic-args" ]
cache_up cache-self-hosted "$READ_ONLY"
cache_run cache-self-hosted RUNNER_ENVIRONMENT=self-hosted
assert "cache-self-hosted: passes" [ "$rc" = 0 ]
assert "cache-self-hosted: builds nothing" [ ! -e "$WORK/rc/rystic-args" ]
assert "cache-self-hosted: the file goes" [ ! -e "$CACHE_ENV" ]
cache_up cache-no-token "$READ_ONLY"
rm -f "$WORK/rc/"* "$CACHE_ENV"
SUB='cache' STATE_OF=rystic-compose-up-state run_case cache-no-token "$FC" "$RC_OUT" RUNNER_ENVIRONMENT=github-hosted
assert "cache-no-token: passes" [ "$rc" = 0 ]
assert "cache-no-token: builds nothing" [ ! -e "$WORK/rc/rystic-args" ]
printf '%s\n' ACTIONS_RUNTIME_TOKEN=tok >"$WORK/state-compose-only/vars/build_cache_env"
SUB='cache' STATE_OF=compose-only run_case cache-compose-file "$FC" "$RC_OUT" RUNNER_ENVIRONMENT=github-hosted
assert "cache-compose-file: passes" [ "$rc" = 0 ]
assert "cache-compose-file: builds nothing" [ ! -e "$WORK/rc/rystic-args" ]
assert "cache-compose-file: the file goes" [ ! -e "$WORK/state-compose-only/vars/build_cache_env" ]
rm -f "$WORK/rc/"* "$WORK/state-rystic-compose-up-state/up-overlay.yaml" "$WORK/state-rystic-compose-up-state/up-tree"
: >"$RC_OVERLAY"
SUB='logs' STATE_OF=rystic-compose-up-state run_case rystic-compose-logs "$FC" "$RC_OUT"
assert "rystic-compose-logs: passes" [ "$rc" = 0 ]
assert "rystic-compose-logs: lists the services" grep -qx 'compose ps -a' "$WORK/rc/rystic-args"
assert "rystic-compose-logs: writes their logs" grep -qF 'a service log line' "$WORK/state-rystic-compose-up-state/logs/compose.log"
assert "rystic-compose-logs: under the run's project" grep -q 'project=rystic-42-test-1' "$WORK/rc/rystic-env"
assert "rystic-compose-logs: no scenario-logs folder without one" [ ! -e "$WORK/state-rystic-compose-up-state/logs/scenario-logs" ]
# A failed scenario's service logs, in folders with nested and spaced names, ride in the logs folder.
SL=$WORK/app/.rystic/scenario-logs
mkdir -p "$SL/checkout flow/nested" "$SL/plain"
echo "web line" >"$SL/checkout flow/web.log"
echo "deep line" >"$SL/checkout flow/nested/db.log"
echo "plain line" >"$SL/plain/api.log"
rm -f "$WORK/rc/"*
SUB='logs' STATE_OF=rystic-compose-up-state run_case rystic-compose-scenario-logs "$FC" "$RC_OUT"
OUTL=$WORK/state-rystic-compose-up-state/logs/scenario-logs
assert "rystic-compose-scenario-logs: passes" [ "$rc" = 0 ]
assert "rystic-compose-scenario-logs: copies a spaced scenario folder" grep -qx 'web line' "$OUTL/checkout flow/web.log"
assert "rystic-compose-scenario-logs: copies nested folders" grep -qx 'deep line' "$OUTL/checkout flow/nested/db.log"
assert "rystic-compose-scenario-logs: copies each scenario" grep -qx 'plain line' "$OUTL/plain/api.log"
assert "rystic-compose-scenario-logs: keeps compose.log" grep -qF 'a service log line' "$WORK/state-rystic-compose-up-state/logs/compose.log"
# A folder older than this run's up is a kept workspace's leftover, and stays out.
rm -rf "$WORK/state-rystic-compose-up-state/logs/scenario-logs"
touch -t 200001010000 "$SL" && SUB='logs' STATE_OF=rystic-compose-up-state run_case rystic-compose-scenario-logs-stale "$FC" "$RC_OUT"
assert "rystic-compose-scenario-logs-stale: leaves it out" [ ! -e "$OUTL" ]
rm -rf "$SL"
rm -f "$WORK/rc/"*
SUB='down' STATE_OF=rystic-compose-up-state run_case rystic-compose-down "$FC" "$RC_OUT" FAKE_RESULTS='{"schema":1}'
assert "rystic-compose-down: passes" [ "$rc" = 0 ]
assert "rystic-compose-down: runs rystic compose down, removing the run's volumes and built images" \
  grep -qx 'compose down -v --remove-orphans --rmi local' "$WORK/rc/rystic-args"
assert "rystic-compose-down: under the run's project" grep -q "^pwd=$WORK/app project=rystic-42-test-1 " "$WORK/rc/rystic-env"
assert "rystic-compose-down: without the credential" grep -q 'license=unset token=unset' "$WORK/rc/rystic-env"
assert "rystic-compose-down: the CLI wrote its results" [ -f "$WORK/app/.rystic/results.json" ]

# An up the CLI refuses, such as one missing a simulator the stack cannot refuse calls to,
# fails with the CLI's own words and the fix, and down then has nothing to stop.
mkdir -p "$WORK/app2" && touch "$WORK/app2/rystic.yaml"
rm -f "$WORK/rc/"*
expect_ok rystic-compose-refused-state "$T" INPUT_WORKING_DIRECTORY="$WORK/app2"
STATE_OF=rystic-compose-refused-state SUB='up' run_case rystic-compose-refused "$T" "$FC" "$RC_OUT" FAKE_UP_EXIT=1
assert "rystic-compose-refused: fails" [ "$rc" != 0 ]
assert "rystic-compose-refused: says rystic compose up failed" grep -qF '::error title=rystic-action::rystic compose up exited 1' <<<"$out"
assert "rystic-compose-refused: shows what the CLI said" grep -qF 'resend is detected but not in rystic.yaml, and this stack cannot refuse every call to it' <<<"$out"
assert "rystic-compose-refused: names the fix for a simulator the stack cannot refuse calls to" \
  grep -qF 'that the stack cannot refuse calls to, run rystic compose up on your machine and commit rystic.yaml' <<<"$out"
assert "rystic-compose-refused: never says a missing simulator alone fails the run" bash -c '! grep -qF "is added by running rystic compose up" <<<"$1"' _ "$out"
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
  assert "report-$step-$result: in the summary" grep -qF "Shipyard: $want_outcome at $want_step" "$WORK/summary-report-$step-$result"
done

# A results file older than this run's up is an earlier run's: never this run's counts.
RESULTS_STAMP=200001010000 report_case report-stale rystic-compose-up-state "$CLI_RESULTS" "${OK_STEPS[@]}" OUTCOME_RUN=success
assert "report-stale: passes" [ "$rc" = 0 ]
assert "report-stale: counts nothing" jq -e '.simulators == [] and .gateway.tallied == false and .outcome == "passed"' "$RESULTS_OUT"
assert "report-stale: leaves the earlier run's file alone" jq -e 'has("outcome") | not' "$WORK/app/.rystic/results.json"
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
# The CLI's own file when the gateway kept no count says so, unlike a file mode's.
report_case report-no-count rystic-compose-up-state '{"schema":1,"simulators":[],"gateway":{"tallied":false,"refused_hosts":[]}}' "${OK_STEPS[@]}" OUTCOME_RUN=success
assert "report-no-count: passes" [ "$rc" = 0 ]
assert "report-no-count: writes the outcome into .rystic/results.json" jq -e '.outcome == "passed" and .gateway.tallied == false' "$WORK/app/.rystic/results.json"

# The install step's time joins the CLI's timings, in seconds to a tenth; a value that is no count of milliseconds is left out.
VARS=$WORK/state-rystic-compose-up-state/vars
printf 6140 >"$VARS/install_ms"
report_case report-timings rystic-compose-up-state '{"schema":1,"simulators":[],"gateway":{"tallied":false,"refused_hosts":[]},"timings":{"up_seconds":95}}' "${OK_STEPS[@]}" OUTCOME_RUN=success
assert "report-timings: passes" [ "$rc" = 0 ]
assert "report-timings: adds install_seconds beside the CLI's" jq -e '.timings == {"up_seconds":95,"install_seconds":6.1}' "$RESULTS_OUT"
assert "report-timings: writes it into .rystic/results.json too" jq -e '.timings.install_seconds == 6.1' "$WORK/app/.rystic/results.json"
report_case report-timings-none rystic-compose-up-state - "${OK_STEPS[@]}" OUTCOME_RUN=failure
assert "report-timings-none: times the install with no CLI file" jq -e '.timings == {"install_seconds":6.1}' "$RESULTS_OUT"
report_case report-timings-odd rystic-compose-up-state '{"schema":1,"simulators":[],"gateway":{"tallied":false,"refused_hosts":[]},"timings":"x"}' "${OK_STEPS[@]}" OUTCOME_RUN=success
assert "report-timings-odd: leaves timings it cannot read as they are" jq -e '.timings == "x" and .outcome == "passed"' "$RESULTS_OUT"
report_case report-timings-null rystic-compose-up-state '{"schema":1,"simulators":[],"gateway":{"tallied":false,"refused_hosts":[]},"timings":null}' "${OK_STEPS[@]}" OUTCOME_RUN=success
assert "report-timings-null: times the install over null timings" jq -e '.timings == {"install_seconds":6.1}' "$RESULTS_OUT"
# An install that did not run this time keeps an earlier run's time out.
report_case report-timings-stale rystic-compose-up-state "$CLI_RESULTS" OUTCOME_INSTALL=skipped OUTCOME_LOGIN=skipped OUTCOME_UP=skipped OUTCOME_START=skipped OUTCOME_RUN=skipped
assert "report-timings-stale: adds no install time" jq -e 'has("timings") | not' "$RESULTS_OUT"
printf 'soon' >"$VARS/install_ms"
report_case report-timings-bad rystic-compose-up-state "$CLI_RESULTS" "${OK_STEPS[@]}" OUTCOME_RUN=success
assert "report-timings-bad: adds no install time" jq -e 'has("timings") | not' "$RESULTS_OUT"
rm -f "$VARS/install_ms"
report_case report-timings-missing rystic-compose-up-state "$CLI_RESULTS" "${OK_STEPS[@]}" OUTCOME_RUN=success
assert "report-timings-missing: adds no install time" jq -e 'has("timings") | not' "$RESULTS_OUT"

# The app's tests and the scenarios are two results, and each failing scenario is named with its label.
LABELED='{"schema":1,"simulators":[],"gateway":{"tallied":false,"refused_hosts":[]},"app_tests":{"status":"pass","exit_code":0},"scenarios":{"results":[{"name":"refund","status":"pass"},{"name":"checkout","status":"fail","reason":"test.sh exited 1","label":"rystic_issue"},{"name":"payout","status":"fail","label":"flaky"},{"name":"invoice","status":"fail","label":null},{"name":"a|b","status":"fail","label":null},{"name":"tax","status":"blocked"}]}}'
report_case report-labels rystic-compose-up-state "$LABELED" "${OK_STEPS[@]}" OUTCOME_RUN=failure
assert "report-labels: passes" [ "$rc" = 0 ]
assert "report-labels: the results keep app_tests" jq -e '.app_tests.status == "pass"' "$RESULTS_OUT"
APPFAIL='{"schema":1,"simulators":[],"gateway":{"tallied":false,"refused_hosts":[]},"app_tests":{"status":"fail","exit_code":2}}'
report_case report-app-fail rystic-compose-up-state "$APPFAIL" "${OK_STEPS[@]}" OUTCOME_RUN=failure
for bad in '"x"' '[]' '{"results":"x"}'; do
  report_case report-bad-scenarios rystic-compose-up-state "{\"schema\":1,\"simulators\":[{\"name\":\"pay\"}],\"gateway\":{\"tallied\":true,\"refused_hosts\":[]},\"scenarios\":$bad,\"app_tests\":{\"status\":null}}" "${OK_STEPS[@]}" OUTCOME_RUN=success
  assert "report-bad-scenarios $bad: passes, the file kept as is" jq -e --argjson b "$bad" '.scenarios == $b and .outcome == "passed"' "$RESULTS_OUT"
done
report_case report-no-labels rystic-compose-up-state '{"schema":1,"simulators":[],"gateway":{"tallied":false,"refused_hosts":[]},"scenarios":{"results":[{"name":"x","status":"fail"}]}}' "${OK_STEPS[@]}" OUTCOME_RUN=failure
report_case report-old-cli rystic-compose-up-state "$CLI_RESULTS" "${OK_STEPS[@]}" OUTCOME_RUN=success

# The summary is what the CLI's own `rystic compose summary` prints for the results, which the
# Shipyard check shows too; a CLI whose help does not name it is never asked.
rm -f "$WORK/rc/"*
report_case report-summary rystic-compose-up-state "$CLI_RESULTS" "${OK_STEPS[@]}" OUTCOME_RUN=success "$FC" "$RC_OUT" FAKE_SUMMARY=1
assert "report-summary: passes" [ "$rc" = 0 ]
assert "report-summary: holds what the CLI printed" grep -qx '### rendered by the CLI' "$WORK/summary-report-summary"
assert "report-summary: asks for the results file with the outcome, and the run's length" \
  grep -qE "^compose summary --seconds [0-9]+ $RESULTS_OUT\$" "$WORK/rc/rystic-args"
assert "report-summary: no heading of its own" bash -c '! grep -qF "Shipyard: passed" "$1"' _ "$WORK/summary-report-summary"
assert "report-summary: says where the full results are" grep -qF 'results.json in the run' "$WORK/summary-report-summary"
rm -f "$WORK/rc/"*
report_case report-summary-old-cli rystic-compose-up-state "$CLI_RESULTS" "${OK_STEPS[@]}" OUTCOME_RUN=failure "$FC" "$RC_OUT"
assert "report-summary-old-cli: passes" [ "$rc" = 0 ]
assert "report-summary-old-cli: never runs summary" bash -c '! grep -q "summary" "$1"' _ "$WORK/rc/rystic-args"
assert "report-summary-old-cli: the outcome alone" grep -qF '### ⚓ Shipyard: failed at run' "$WORK/summary-report-summary-old-cli"
assert "report-summary-old-cli: says the CLI is too old for more" grep -qF 'older than the one that writes' "$WORK/summary-report-summary-old-cli"
rm -f "$WORK/rc/"*
report_case report-summary-fails rystic-compose-up-state "$CLI_RESULTS" "${OK_STEPS[@]}" OUTCOME_RUN=success "$FC" "$RC_OUT" FAKE_SUMMARY=1 FAKE_SUMMARY_EXIT=2
assert "report-summary-fails: passes" [ "$rc" = 0 ]
assert "report-summary-fails: warns" grep -qF '::warning title=rystic-action::rystic compose summary exited 2' <<<"$out"
assert "report-summary-fails: the outcome alone, nothing the CLI half wrote" bash -c 'grep -qF "### ⚓ Shipyard: passed" "$1" && ! grep -qx partial "$1"' _ "$WORK/summary-report-summary-fails"

report_case report-summary-no-cli rystic-compose-up-state "$CLI_RESULTS" OUTCOME_INSTALL=failure OUTCOME_LOGIN=skipped OUTCOME_UP=skipped OUTCOME_START=skipped OUTCOME_RUN=skipped
assert "report-summary-no-cli: the outcome alone" grep -qF '### ⚓ Shipyard: failed at install' "$WORK/summary-report-summary-no-cli"
assert "report-summary-no-cli: blames no older CLI" bash -c '! grep -qF "older than" "$1"' _ "$WORK/summary-report-summary-no-cli"
report_case report-summary-empty rystic-compose-up-state "$CLI_RESULTS" "${OK_STEPS[@]}" OUTCOME_RUN=success "$FC" "$RC_OUT" FAKE_SUMMARY=1 FAKE_SUMMARY_EMPTY=1
assert "report-summary-empty: warns" grep -qF '::warning title=rystic-action::rystic compose summary printed nothing' <<<"$out"
assert "report-summary-empty: the outcome alone, blaming no older CLI" bash -c 'grep -qF "### ⚓ Shipyard: passed" "$1" && ! grep -qF "older than" "$1"' _ "$WORK/summary-report-summary-empty"
report_case report-summary-help-fails rystic-compose-up-state "$CLI_RESULTS" "${OK_STEPS[@]}" OUTCOME_RUN=success "$FC" "$RC_OUT" FAKE_HELP_EXIT=1
assert "report-summary-help-fails: warns" grep -qF '::warning title=rystic-action::rystic help failed' <<<"$out"
assert "report-summary-help-fails: blames no older CLI" bash -c 'grep -qF "### ⚓ Shipyard: passed" "$1" && ! grep -qF "older than" "$1"' _ "$WORK/summary-report-summary-help-fails"
assert "report-summary-help-fails: names the CLI that writes it" grep -qF 'rystic-version latest does' "$WORK/summary-report-summary-help-fails"
# The file modes have no CLI results: the report still writes the outcome.
expect_ok report-stack-state "$L" "$STACK"
SUB='report' STATE_OF=report-stack-state run_case report-stack GITHUB_OUTPUT="$WORK/output-report-stack" "${OK_STEPS[@]}" OUTCOME_RUN=failure
assert "report-stack: passes" [ "$rc" = 0 ]
assert "report-stack: outcome failed at run" jq -e '.schema == 1 and .simulators == [] and .gateway.tallied == false and .outcome == "failed" and .failing_step == "run"' \
  "$WORK/state-report-stack-state/results.json"
assert "report-stack: no summary without GITHUB_STEP_SUMMARY, and no error" bash -c '! grep -q "^::error" <<<"$1"' _ "$out"

# GitHub refuses a composite step key outside this list, and actionlint does not read action.yml.
assert "action.yml: every step uses only keys a composite step takes" bash -c 'k=$(sed -n "/^  steps:/,\$p" "$1/action.yml" | grep -E "^(    - |      )[a-z-]+:" | sed -E "s/^ +(- )?//; s/:.*//"); grep -qx id <<<"$k" && ! grep -vxE "id|if|name|uses|with|run|env|continue-on-error|working-directory|shell" <<<"$k"' _ "$ROOT"
# --- a pull request's base commit ----------------------------------------------------
# A git that records its calls, in place of the real one.
mkdir -p "$WORK/fakegit"
printf '%s\n' '#!/usr/bin/env bash' \
  'case "$*" in' \
  '  *rev-parse*) echo "$PWD"; exit 0 ;;' \
  '  *cat-file*) [ -z "${FAKE_HAS_COMMIT:-}" ] || exit 0; exit 1 ;;' \
  '  *fetch*) echo "$PWD $*" >>"$FAKE_OUT/git-fetch"; [ -z "${FAKE_FETCH_EXIT:-}" ] || { echo "fatal: server does not allow request for unadvertised object" >&2; exit "$FAKE_FETCH_EXIT"; } ;;' \
  'esac' >"$WORK/fakegit/git"
chmod +x "$WORK/fakegit/git"
BASE_SHA=0123456789abcdef0123456789abcdef01234567
mkdir -p "$WORK/gitout"
base_case() {
  local name=$1 event=$2
  shift 2
  rm -f "$WORK/gitout/git-fetch"
  SUB=base run_case "$name" PATH="$WORK/fakegit:$PATH" FAKE_OUT="$WORK/gitout" GITHUB_EVENT_PATH="$WORK/event-$name.json" "$@"
  : "$event"
}
for ev in pull_request pull_request_target; do
  printf '{"pull_request":{"base":{"sha":"%s"}}}' "$BASE_SHA" >"$WORK/event-base-$ev.json"
  base_case "base-$ev" x GITHUB_EVENT_NAME="$ev"
  assert "base-$ev: passes" [ "$rc" = 0 ]
  assert "base-$ev: fetches the base sha, shallow, without tags, in the repository" \
    grep -qF "fetch --no-tags --depth=1 origin $BASE_SHA" "$WORK/gitout/git-fetch"
  assert "base-$ev: in the repository" grep -qF "$WORK " "$WORK/gitout/git-fetch"
done
base_case base-have-commit x GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_PATH="$WORK/event-base-pull_request.json" FAKE_HAS_COMMIT=1
assert "base-have-commit: passes and fetches nothing, so a full clone stays whole" bash -c '[ "$1" = 0 ] && [ ! -e "$2" ]' _ "$rc" "$WORK/gitout/git-fetch"
printf '{"ref":"refs/heads/main"}' >"$WORK/event-base-push.json"
base_case base-push x GITHUB_EVENT_NAME=push
assert "base-push: passes" [ "$rc" = 0 ]
assert "base-push: fetches nothing" [ ! -e "$WORK/gitout/git-fetch" ]
printf '{"pull_request":' >"$WORK/event-base-malformed.json"
base_case base-malformed x GITHUB_EVENT_NAME=pull_request
assert "base-malformed: passes" [ "$rc" = 0 ]
assert "base-malformed: fetches nothing" [ ! -e "$WORK/gitout/git-fetch" ]
assert "base-malformed: says why" grep -q '^::\(notice\|warning\)' <<<"$out"
printf '{"pull_request":{"base":{"sha":"--upload-pack=x"}}}' >"$WORK/event-base-badsha.json"
base_case base-badsha x GITHUB_EVENT_NAME=pull_request
assert "base-badsha: passes and fetches nothing" bash -c '[ "$1" = 0 ] && [ ! -e "$2" ]' _ "$rc" "$WORK/gitout/git-fetch"
base_case base-no-event x GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_PATH=
assert "base-no-event: passes and fetches nothing" bash -c '[ "$1" = 0 ] && [ ! -e "$2" ]' _ "$rc" "$WORK/gitout/git-fetch"
printf '{"pull_request":{"base":{"sha":"%s"}}}' "$BASE_SHA" >"$WORK/event-base-failed.json"
base_case base-failed x GITHUB_EVENT_NAME=pull_request FAKE_FETCH_EXIT=128
assert "base-failed: the run continues" [ "$rc" = 0 ]
assert "base-failed: says so, without failing" grep -q '^::\(notice\|warning\).*base commit' <<<"$out"
assert "base-failed: no error annotation" bash -c '! grep -q "^::error" <<<"$1"' _ "$out"
# No git at all: the notice, never a failure.
mkdir -p "$WORK/brokengit"
printf '%s\n' '#!/usr/bin/env bash' 'exit 1' >"$WORK/brokengit/git"
chmod +x "$WORK/brokengit/git"
SUB=base run_case base-no-git PATH="$WORK/brokengit:$PATH" GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_PATH="$WORK/event-base-failed.json" GITHUB_WORKSPACE="$WORK"
assert "base-no-git: passes" [ "$rc" = 0 ]
assert "base-no-git: says so" grep -q '^::notice' <<<"$out"

# --- the baseline: the base commit's earlier results, and this run's saved ------------
# A git that answers for the trees, and a curl that serves the API's answers from
# files and records its arguments and its config on stdin.
mkdir -p "$WORK/bgit" "$WORK/bcurl" "$WORK/bout"
printf '%s\n' '#!/usr/bin/env bash' \
  'case "$*" in' \
  '  *--show-toplevel*) echo "$PWD" ;;' \
  '  *--show-prefix*) echo "${FAKE_PREFIX:-}" ;;' \
  '  *cat-file*) [ -n "${FAKE_HAS_COMMIT:-}" ] || exit 1 ;;' \
  '  *"HEAD^{tree}"*) echo "$FAKE_HEAD_TREE" ;;' \
  '  *"rev-parse"*"^{tree}"*) echo "$FAKE_BASE_TREE" ;;' \
  '  *) exit 1 ;;' \
  'esac' >"$WORK/bgit/git"
printf '%s\n' '#!/usr/bin/env bash' \
  'o=/dev/stdout url=""' \
  'while [ $# -gt 0 ]; do case $1 in -o) o=$2; shift ;; http*) url=$1 ;; esac; echo "$1" >>"$FAKE_OUT/curl-args"; shift; done' \
  'cat >>"$FAKE_OUT/curl-config"' \
  'echo "$url" >>"$FAKE_OUT/curl-urls"' \
  'case $url in' \
  '  *"/actions/artifacts?"*) [ -z "${FAKE_CURL_EXIT:-}" ] || { printf 000; exit "$FAKE_CURL_EXIT"; }; cat "$FAKE_LIST" >"$o"; printf "%s" "${FAKE_LIST_STATUS:-200}" ;;' \
  '  *"/actions/runs/"*) cat "$FAKE_RUN" >"$o"; printf 200 ;;' \
  '  *"/zip") cp "$FAKE_ZIP" "$o"; printf 200 ;;' \
  '  *) printf 404 ;;' \
  'esac' >"$WORK/bcurl/curl"
chmod +x "$WORK/bgit/git" "$WORK/bcurl/curl"
BASE_TREE=1111111111111111111111111111111111111111
HEAD_TREE=2222222222222222222222222222222222222222
# dir_key DIR: the first 12 hex of the SHA-256 of the repository-relative working directory.
dir_key() { python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:12])' "$1"; }
ROOT_KEY=$(dir_key .)
GH_TOKEN_VALUE=ghs_thejobstokenvalue0123456789
artifact() { # artifact ID CREATED HEAD_REPO_ID EXPIRED RUN_ID
  printf '{"id":%s,"name":"rystic-baseline-%s","expired":%s,"created_at":"%s","archive_download_url":"https://api.github.com/repos/o/r/actions/artifacts/%s/zip","workflow_run":{"id":%s,"repository_id":1001,"head_repository_id":%s,"head_sha":"sha-of-run-%s"}}' \
    "$1" "$BASE_TREE" "$4" "$2" "$1" "$5" "$3" "$5"
}
printf '{"total_count":3,"artifacts":[%s,%s,%s]}' "$(artifact 13 2026-11-01T00:00:00Z 1001 false 499)" \
  "$(artifact 12 2026-11-12T00:00:00Z 2002 false 502)" "$(artifact 11 2026-11-10T00:00:00Z 1001 false 501)" >"$WORK/list-found.json"
printf '{"total_count":1,"artifacts":[%s]}' "$(artifact 12 2026-11-12T00:00:00Z 2002 false 502)" >"$WORK/list-fork.json"
printf '{"total_count":2,"artifacts":[%s,%s]}' "$(artifact 12 2026-11-12T00:00:00Z 2002 false 502)" "$(artifact 13 2026-11-01T00:00:00Z 1001 true 499)" >"$WORK/list-expired.json"
printf '{"total_count":0,"artifacts":[]}' >"$WORK/list-none.json"
printf '{"total_count":1,"artifacts":[' >"$WORK/list-malformed.json"
printf '{"message":"Resource not accessible by integration"}' >"$WORK/list-403.json"
printf '{"id":501,"event":"push","html_url":"https://github.com/o/r/actions/runs/501","head_sha":"sha-of-run-501"}' >"$WORK/run-501.json"
BASE_RESULTS='{"schema":1,"simulators":[],"gateway":{"tallied":false},"scenarios":{"results":[{"name":"refund","status":"pass"}]}}'
mkdir -p "$WORK/zipsrc"
printf '%s' "$BASE_RESULTS" >"$WORK/zipsrc/results.json"
printf 'x' >"$WORK/zipsrc/other.txt"
python3 -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z: z.write(sys.argv[2], "results.json")
with zipfile.ZipFile(sys.argv[3], "w") as z: z.write(sys.argv[4], "other.txt")' \
  "$WORK/good.zip" "$WORK/zipsrc/results.json" "$WORK/no-results.zip" "$WORK/zipsrc/other.txt"
pr_event() { # pr_event FILE EVENT_HEAD_REPO_ID
  printf '{"pull_request":{"base":{"sha":"%s"},"head":{"repo":{"id":%s}}},"repository":{"id":1001,"full_name":"o/r"}}' "$BASE_SHA" "$2" >"$1"
}
pr_event "$WORK/event-pr.json" 1001
pr_event "$WORK/event-fork-pr.json" 2002
printf '{"ref":"refs/heads/main","repository":{"id":1001,"full_name":"o/r"}}' >"$WORK/event-push.json"
BASELINE=$WORK/app/.rystic/baseline.json
# baseline_case NAME LIST VAR=VALUE...: looks up the baseline on a pull request,
# the API listing the file LIST.
baseline_case() {
  local name=$1 list=$2
  shift 2
  rm -f "$BASELINE" "$WORK/bout/"*
  SUB=baseline STATE_OF=rystic-compose-up-state run_case "$name" PATH="$WORK/bgit:$WORK/bcurl:$PATH" FAKE_OUT="$WORK/bout" \
    FAKE_LIST="$list" FAKE_RUN="$WORK/run-501.json" FAKE_ZIP="$WORK/good.zip" FAKE_HAS_COMMIT=1 \
    FAKE_BASE_TREE="$BASE_TREE" FAKE_HEAD_TREE="$HEAD_TREE" GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_PATH="$WORK/event-pr.json" \
    GITHUB_REPOSITORY=o/r GITHUB_API_URL=https://api.github.com GITHUB_SERVER_URL=https://github.com \
    INPUT_GITHUB_TOKEN="$GH_TOKEN_VALUE" "$@"
}
missing_is() { jq -e --arg c "$1" '(keys == ["missing"]) and .missing.cause == $c and (.missing.reason | type == "string" and length > 0)' "$BASELINE" >/dev/null; }

baseline_case baseline-found "$WORK/list-found.json"
assert "baseline-found: passes" [ "$rc" = 0 ]
assert "baseline-found: lists the base tree's artifacts by name" grep -qF "/repos/o/r/actions/artifacts?name=rystic-baseline-$BASE_TREE-$ROOT_KEY&" "$WORK/bout/curl-urls"
assert "baseline-found: the newest of the repository's own runs, never the fork's newer one" grep -qF '/actions/artifacts/11/zip' "$WORK/bout/curl-urls"
assert "baseline-found: writes the baseline with that run's results" jq -e --arg t "$BASE_TREE" --argjson r "$BASE_RESULTS" \
  '.baseline.tree == $t and .baseline.commit == "sha-of-run-501" and .baseline.event == "push"
   and .baseline.run_url == "https://github.com/o/r/actions/runs/501" and .baseline.results == $r and (has("missing") | not)' "$BASELINE"
assert "baseline-found: the token goes on stdin, never in the arguments" bash -c '! grep -qF "$1" "$2" && grep -qF "$1" "$3"' _ "$GH_TOKEN_VALUE" "$WORK/bout/curl-args" "$WORK/bout/curl-config"
assert "baseline-found: never prints the token" bash -c '! grep -qF "$1" <<<"$2"' _ "$GH_TOKEN_VALUE" "$out"
assert "baseline-found: every call has a time limit" grep -qx -- '--max-time' "$WORK/bout/curl-args"
assert "baseline-found: each call retries at most once, so the lookup stays short" \
  bash -c '[ "$(grep -A1 -x -- --retry "$1" | grep -vx -- --retry | grep -vx -- -- | sort -u)" = 1 ]' _ "$WORK/bout/curl-args"
baseline_case baseline-pull_request_target "$WORK/list-found.json" GITHUB_EVENT_NAME=pull_request_target
assert "baseline-pull_request_target: writes the baseline" jq -e '.baseline.commit == "sha-of-run-501"' "$BASELINE"

baseline_case baseline-fork-only "$WORK/list-fork.json"
assert "baseline-fork-only: passes" [ "$rc" = 0 ]
assert "baseline-fork-only: a fork's run is no baseline" missing_is no_run
assert "baseline-fork-only: downloads nothing" bash -c '! grep -q "/zip$" "$1"' _ "$WORK/bout/curl-urls"
assert "baseline-fork-only: a notice" grep -q '^::notice' <<<"$out"

baseline_case baseline-none "$WORK/list-none.json"
assert "baseline-none: no run" missing_is no_run

baseline_case baseline-expired "$WORK/list-expired.json"
assert "baseline-expired: passes" [ "$rc" = 0 ]
assert "baseline-expired: expired" missing_is expired

baseline_case baseline-403 "$WORK/list-403.json" FAKE_LIST_STATUS=403
assert "baseline-403: passes" [ "$rc" = 0 ]
assert "baseline-403: no permission" missing_is no_permission
assert "baseline-403: names the permission" jq -e '.missing.reason | contains("actions: read")' "$BASELINE"
assert "baseline-403: no error annotation" bash -c '! grep -q "^::error" <<<"$1"' _ "$out"

baseline_case baseline-500 "$WORK/list-403.json" FAKE_LIST_STATUS=502
assert "baseline-500: passes, as no run" bash -c '[ "$1" = 0 ]' _ "$rc"
assert "baseline-500: no run" missing_is no_run

baseline_case baseline-404 "$WORK/list-403.json" FAKE_LIST_STATUS=404
assert "baseline-404: no run, since the repository itself was not found" missing_is no_run
assert "baseline-404: names the token's access, not actions: read" jq -e '.missing.reason | contains("actions: read") | not' "$BASELINE"

baseline_case baseline-timeout "$WORK/list-found.json" FAKE_CURL_EXIT=28
assert "baseline-timeout: passes, as no run" bash -c '[ "$1" = 0 ]' _ "$rc"
assert "baseline-timeout: no run" missing_is no_run
assert "baseline-timeout: one status in the reason" jq -e '.missing.reason | contains("HTTP 000)")' "$BASELINE"

baseline_case baseline-no-commit "$WORK/list-found.json" FAKE_HAS_COMMIT=
assert "baseline-no-commit: passes" [ "$rc" = 0 ]
assert "baseline-no-commit: not fetched" missing_is not_fetched
assert "baseline-no-commit: asks the API nothing" [ ! -e "$WORK/bout/curl-urls" ]

baseline_case baseline-no-sha "$WORK/list-found.json" GITHUB_EVENT_PATH="$WORK/event-push.json"
assert "baseline-no-sha: not fetched" missing_is not_fetched

printf '{"missing":{"cause":"no_run","reason":"an earlier pull request'"'"'s"}}' >"$BASELINE"
SUB=baseline STATE_OF=rystic-compose-up-state run_case baseline-push PATH="$WORK/bgit:$WORK/bcurl:$PATH" FAKE_OUT="$WORK/bout" \
  FAKE_LIST="$WORK/list-found.json" GITHUB_EVENT_NAME=push GITHUB_EVENT_PATH="$WORK/event-push.json" GITHUB_REPOSITORY=o/r INPUT_GITHUB_TOKEN=x
assert "baseline-push: passes" [ "$rc" = 0 ]
assert "baseline-push: looks nothing up, and an earlier run's file is gone" bash -c '[ ! -e "$1" ] && [ ! -e "$2" ]' _ "$BASELINE" "$WORK/bout/curl-urls"

baseline_case baseline-malformed "$WORK/list-malformed.json"
assert "baseline-malformed: passes" [ "$rc" = 0 ]
assert "baseline-malformed: no run" missing_is no_run

baseline_case baseline-zip-without-results "$WORK/list-found.json" FAKE_ZIP="$WORK/no-results.zip"
assert "baseline-zip-without-results: passes" [ "$rc" = 0 ]
assert "baseline-zip-without-results: no run" missing_is no_run

printf 'not a zip' >"$WORK/not.zip"
baseline_case baseline-bad-zip "$WORK/list-found.json" FAKE_ZIP="$WORK/not.zip"
assert "baseline-bad-zip: passes, as no run" bash -c '[ "$1" = 0 ] && jq -e ".missing.cause == \"no_run\"" "$2" >/dev/null' _ "$rc" "$BASELINE"

# A stack file has no rystic compose to read a baseline: nothing is looked up.
rm -f "$WORK/bout/"*
STATE_OF=report-stack-state SUB=baseline run_case baseline-stack PATH="$WORK/bgit:$WORK/bcurl:$PATH" FAKE_OUT="$WORK/bout" \
  GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_PATH="$WORK/event-pr.json" GITHUB_REPOSITORY=o/r INPUT_GITHUB_TOKEN=x
assert "baseline-stack: passes and asks nothing" bash -c '[ "$1" = 0 ] && [ ! -e "$2" ]' _ "$rc" "$WORK/bout/curl-urls"

# save_case NAME EVENT_NAME EVENT_FILE RESULTS: runs save after a run whose results were RESULTS.
SAVED=$WORK/state-rystic-compose-up-state/baseline/results.json
save_case() {
  local name=$1 ev=$2 file=$3 results=$4
  shift 4
  rm -f "$WORK/output-$name" "$SAVED"
  printf '%s' "$results" >"$RESULTS_OUT"
  SUB=save STATE_OF=rystic-compose-up-state run_case "$name" PATH="$WORK/bgit:$PATH" FAKE_HEAD_TREE="$HEAD_TREE" \
    GITHUB_EVENT_NAME="$ev" GITHUB_EVENT_PATH="$file" GITHUB_OUTPUT="$WORK/output-$name" "$@"
}
WITH_SCENARIOS='{"schema":1,"simulators":[],"gateway":{"tallied":false},"scenarios":{"results":[{"name":"x","status":"fail","label":null}]},"outcome":"failed","failing_step":"run"}'
save_case save-push push "$WORK/event-push.json" "$WITH_SCENARIOS"
assert "save-push: passes" [ "$rc" = 0 ]
assert "save-push: names the artifact for HEAD's tree" grep -qxF "name=rystic-baseline-$HEAD_TREE-$ROOT_KEY" "$WORK/output-save-push"
assert "save-push: keeps the results as results.json" jq -e --argjson r "$WITH_SCENARIOS" '. == $r' "$SAVED"
save_case save-pr pull_request "$WORK/event-pr.json" "$WITH_SCENARIOS"
assert "save-pr: a pull request from the repository itself saves" grep -qxF "name=rystic-baseline-$HEAD_TREE-$ROOT_KEY" "$WORK/output-save-pr"
save_case save-fork pull_request "$WORK/event-fork-pr.json" "$WITH_SCENARIOS"
assert "save-fork: a fork's pull request saves nothing" bash -c '[ "$1" = 0 ] && ! grep -q "^name=rystic-baseline" "$2" 2>/dev/null && [ ! -e "$3" ]' _ "$rc" "$WORK/output-save-fork" "$SAVED"
save_case save-target pull_request_target "$WORK/event-pr.json" "$WITH_SCENARIOS"
assert "save-target: pull_request_target saves nothing" bash -c '! grep -q "^name=rystic-baseline" "$1" 2>/dev/null' _ "$WORK/output-save-target"
save_case save-no-scenarios push "$WORK/event-push.json" '{"schema":1,"simulators":[],"gateway":{"tallied":false},"outcome":"passed","failing_step":null}'
assert "save-no-scenarios: saves nothing" bash -c '[ "$1" = 0 ] && ! grep -q "^name=rystic-baseline" "$2" 2>/dev/null' _ "$rc" "$WORK/output-save-no-scenarios"
save_case save-no-head-repo pull_request <(printf '{"pull_request":{"head":{"repo":null}},"repository":{"id":1001}}') "$WITH_SCENARIOS"
assert "save-no-head-repo: a deleted fork saves nothing" bash -c '! grep -q "^name=rystic-baseline" "$1" 2>/dev/null' _ "$WORK/output-save-no-head-repo"
# Each working directory keeps its own baseline: the root and two apps of one tree never share a name.
names=''
for prefix in '' 'apps/a/' 'apps/b/'; do
  dir=${prefix%/}
  dir=${dir:-.}
  save_case "save-dir-${dir//\//-}" push "$WORK/event-push.json" "$WITH_SCENARIOS" FAKE_PREFIX="$prefix"
  want="rystic-baseline-$HEAD_TREE-$(dir_key "$dir")"
  assert "save-dir $dir: names the artifact for its tree and directory" grep -qxF "name=$want" "$WORK/output-save-dir-${dir//\//-}"
  baseline_case "baseline-dir-${dir//\//-}" "$WORK/list-found.json" FAKE_PREFIX="$prefix"
  assert "baseline-dir $dir: looks up the same key" grep -qF "?name=rystic-baseline-$BASE_TREE-$(dir_key "$dir")&" "$WORK/bout/curl-urls"
  names="$names$(grep '^name=' "$WORK/output-save-dir-${dir//\//-}")"$'\n'
done
assert "save-dir: three directories, three names" [ "$(sort -u <<<"$names" | grep -c .)" = 3 ]
assert "action.yml: the baseline upload keeps 90 days" bash -c 'grep -A8 "rystic-baseline\|steps.save.outputs.name" "$1/action.yml" | grep -q "retention-days: 90"' _ "$ROOT"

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
        with open(work + "/shipyard-path", "w") as f: f.write(self.path)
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

# started tells Shipyard the run began, so its check shows in progress.
# started goes to the App that RYSTIC_RESULTS_URL names, which OIDC points at the fake.
started_case() {
  local name=$1 status=$2 answer=$3 of=$4
  shift 4
  printf '%s' "$status" >"$WORK/shipyard-status"
  printf '%s' "$answer" >"$WORK/shipyard-answer"
  rm -f "$WORK/shipyard-body" "$WORK/shipyard-auth" "$WORK/shipyard-path" "$WORK/oidc-request"
  SUB='started' STATE_OF=$of run_case "$name" "$@"
}
started_case started-ok 200 '{"check_run_url":"https://github.com/acme/web/runs/7"}' post-check "${OIDC[@]}"
assert "started-ok: passes" [ "$rc" = 0 ]
assert "started-ok: calls the started route" [ "$(cat "$WORK/shipyard-path")" = /v1/runs/started ]
assert "started-ok: for Shipyard's audience" grep -qiF 'audience=https%3A%2F%2Fapp.rystic.ai' "$WORK/oidc-request"
assert "started-ok: sends the OIDC token" [ "$(cat "$WORK/shipyard-auth")" = 'Bearer oidc-header.oidc-claims.oidc-signature' ]
assert "started-ok: sends no body" [ ! -s "$WORK/shipyard-body" ]
assert "started-ok: names the check" grep -qF 'https://github.com/acme/web/runs/7' <<<"$out"
assert "started-ok: masks the OIDC token" grep -qx '::add-mask::oidc-header.oidc-claims.oidc-signature' <<<"$out"
never_echoes "started-ok: OIDC token" 'oidc-header.oidc-claims.oidc-signature'
started_case started-refused 403 '{"error":"Shipyard is not installed on acme/web"}' post-check "${OIDC[@]}"
assert "started-refused: never fails the run" [ "$rc" = 0 ]
assert "started-refused: says why, as a notice" grep -qF '::notice title=rystic-action::Shipyard did not take the start of the run (HTTP 403): Shipyard is not installed on acme/web' <<<"$out"
# An App that does not take starts yet answers 404 with no JSON.
started_case started-unknown 404 '404 page not found' post-check "${OIDC[@]}"
assert "started-unknown: never fails the run" [ "$rc" = 0 ]
assert "started-unknown: says the check comes with the results" grep -qF '::notice title=rystic-action::Shipyard does not show runs in progress yet, so its check appears once the results are in' <<<"$out"
started_case started-unreachable 200 '{}' post-check "${OIDC[@]}" RYSTIC_RESULTS_URL="http://127.0.0.1:$CLOSED/v1/results"
assert "started-unreachable: never fails the run" bash -c '[ "$1" = 0 ] && grep -qF "::notice title=rystic-action::Shipyard did not take the start" <<<"$2"' _ "$rc" "$out"
started_case started-no-permission 200 '{}' post-check
assert "started-no-permission: sends nothing and passes, leaving the warning to post" bash -c '[ "$1" = 0 ] && [ ! -e "$2" ] && [ -z "$3" ]' _ "$rc" "$WORK/shipyard-path" "$out"
started_case started-off 200 '{}' post-off-check "${OIDC[@]}"
assert "started-off: does nothing without post-results" bash -c '[ "$1" = 0 ] && [ -z "$2" ] && [ ! -e "$3" ]' _ "$rc" "$out" "$WORK/shipyard-path"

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

# --- trading the job's OIDC token for a key, with neither license nor token set ----------
# A fake GitHub OIDC endpoint and exchange. The exchange answers each POST with
# the next line of $WORK/exchange-script, "STATUS RETRY-AFTER BODY" (- for no
# Retry-After, _ for a space in one), and records the Authorization of each in $WORK/exchange-auth.
cat >"$WORK/fake-exchange.py" <<'PY'
import base64, json, sys, http.server, socketserver, urllib.parse
work = sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def answer(self, status, body, headers=()):
        self.send_response(status)
        for k, v in headers: self.send_header(k, v)
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        with open(work + "/exchange-oidc-request", "w") as f:
            f.write(self.headers.get("Authorization", "") + "\n" + u.query + "\n")
        value = "" if open(work + "/exchange-oidc-empty").read() == "1" else "ex-oidc-header.ex-oidc-claims.ex-oidc-signature"
        self.answer(200, json.dumps({"value": value}).encode())
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0") or "0")
        self.rfile.read(n)
        with open(work + "/exchange-auth", "a") as f: f.write(self.headers.get("Authorization", "") + "\n")
        lines = open(work + "/exchange-script").read().split("\n")
        line, rest = lines[0], [l for l in lines[1:] if l]
        open(work + "/exchange-script", "w").write("\n".join(rest) + ("\n" if rest else ""))
        status, retry, body = line.split(" ", 2)
        self.answer(int(status), body.encode(), [] if retry == "-" else [("Retry-After", retry.replace("_", " "))])
socketserver.TCPServer.allow_reuse_address = True
socketserver.TCPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
EXCHANGE_PORT=$(free_port)
python3 "$WORK/fake-exchange.py" "$EXCHANGE_PORT" "$WORK" >/dev/null 2>&1 &
EXCHANGE_PID=$!
trap 'rm -rf "$WORK"; kill ${SERVER_PID:-} ${SHIPYARD_PID:-} ${EXCHANGE_PID:-} 2>/dev/null' EXIT
for _ in $(seq 50); do curl -fsS -o /dev/null "http://127.0.0.1:$EXCHANGE_PORT/up" 2>/dev/null && break; sleep 0.1; done
EX_OIDC=(ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$EXCHANGE_PORT/token?api-version=2.0" ACTIONS_ID_TOKEN_REQUEST_TOKEN=ex-request-token-5678
  RYSTIC_EXCHANGE_URL="http://127.0.0.1:$EXCHANGE_PORT/api/github/exchange")
EX_JWT=ex-oidc-header.ex-oidc-claims.ex-oidc-signature
EX_KEY=rys_EXCHANGEDkeyEXCHANGEDkeyEXCHANGEDkey0123456
# A sleep that records how long it was asked to wait, in $WORK/sleeps, and returns at once.
mkdir -p "$WORK/sleepbin"
printf '%s\n' '#!/usr/bin/env bash' 'echo "$1" >>"$FAKE_DOCKER_OUT/sleeps"' >"$WORK/sleepbin/sleep"
chmod +x "$WORK/sleepbin/sleep"
# exchange_case NAME SCRIPT VAR=VALUE...: runs login after a check with
# neither credential, the exchange answering SCRIPT's lines in turn.
exchange_case() {
  local name=$1 script=$2
  shift 2
  printf '%s\n' "$script" >"$WORK/exchange-script"
  printf '%s' "${OIDC_EMPTY:-0}" >"$WORK/exchange-oidc-empty"
  rm -f "$WORK/exchange-auth" "$WORK/exchange-oidc-request" "$WORK/stdin" "$WORK/login-args" "$WORK/sleeps"
  run_case "$name-check" "$STACK" "${EX_OIDC[@]}"
  STATE_OF=$name-check SUB='login' run_case "$name" "${EX_OIDC[@]}" PATH="$WORK/sleepbin:$WORK/fakebin:$PATH" FAKE_DOCKER_OUT="$WORK" "$@"
}
sleeps() { if [ -f "$WORK/sleeps" ]; then tr '\n' ' ' <"$WORK/sleeps" | sed 's/ $//'; fi; }
posts() { if [ -f "$WORK/exchange-auth" ]; then wc -l <"$WORK/exchange-auth" | tr -d ' '; else echo 0; fi; }

# With neither credential and no OIDC token, check says both ways to fix it.
expect_fail exchange-no-permission 'grant the job permissions: id-token: write' "$STACK"
assert "exchange-no-permission: names the link page" grep -qF 'https://www.rystic.ai/github/connect' <<<"$out"
assert "exchange-no-permission: names the key secret" grep -qF 'RYSTIC_TOKEN' <<<"$out"
expect_fail exchange-half-permission 'id-token: write' "$STACK" ACTIONS_ID_TOKEN_REQUEST_URL=http://127.0.0.1:1/token
expect_ok exchange-check "$STACK" "${EX_OIDC[@]}"
assert "exchange-check: saves the exchange credential" grep -qx exchange "$WORK/state-exchange-check/vars/credential"
assert "exchange-check: makes no request" [ "$(posts)" = 0 ]

exchange_case exchange-ok "200 - {\"token\":\"$EX_KEY\",\"expires_at\":\"2026-11-13T23:00:00Z\",\"org\":\"Acme\"}"
assert "exchange-ok: passes" [ "$rc" = 0 ]
assert "exchange-ok: asks GitHub with the request token" grep -qx 'bearer ex-request-token-5678' "$WORK/exchange-oidc-request"
assert "exchange-ok: for the exchange's audience" grep -qiF 'api-version=2.0&audience=https%3A%2F%2Fwww.rystic.ai' "$WORK/exchange-oidc-request"
assert "exchange-ok: not Shipyard's" bash -c '! grep -qiF app.rystic.ai "$1"' _ "$WORK/exchange-oidc-request"
assert "exchange-ok: posts the OIDC token once" [ "$(cat "$WORK/exchange-auth")" = "Bearer $EX_JWT" ]
assert "exchange-ok: masks the key" grep -qxF "::add-mask::$EX_KEY" <<<"$out"
assert "exchange-ok: masks both tokens before anything else it prints" \
  [ "$(head -n 2 <<<"$out")" = "::add-mask::$EX_JWT"$'\n'"::add-mask::$EX_KEY" ]
assert "exchange-ok: names the org" grep -qF 'Acme' <<<"$out"
never_echoes "exchange-ok: key" "$EX_KEY"
never_echoes "exchange-ok: OIDC token" "$EX_JWT"
never_echoes "exchange-ok: request token" ex-request-token-5678
assert "exchange-ok: logs in as the token user" grep -q -- '-u token' "$WORK/login-args"
assert "exchange-ok: with the key" [ "$(cat "$WORK/stdin")" = "$EX_KEY" ]
assert "exchange-ok: leaves no answer behind" bash -c '! grep -rqF "$1" "$2" --exclude=exchanged_key' _ "$EX_KEY" "$WORK/state-exchange-ok-check"
assert "exchange-ok: the key file is the user's alone" bash -c '[ "$(ls -l "$1" | cut -c1-10)" = "-rw-------" ]' _ "$WORK/state-exchange-ok-check/vars/exchanged_key"
STATE_OF=exchange-ok-check SUB='up' run_case exchange-up RYSTIC_LICENSE=from-the-runner PATH="$WORK/fakebin:$PATH" FAKE_DOCKER_OUT="$WORK"
assert "exchange-up: passes" [ "$rc" = 0 ]
assert "exchange-up: the stack gets the key as RYSTIC_TOKEN" grep -qx "license=unset token=$EX_KEY token_file=unset" "$WORK/up-env"
assert "exchange-up: removes the key, which nothing after it reads" [ ! -e "$WORK/state-exchange-ok-check/vars/exchanged_key" ]
exchange_case exchange-down-state "200 - {\"token\":\"$EX_KEY\"}"
STATE_OF=exchange-down-state-check SUB='down' run_case exchange-down PATH="$WORK/fakebin:$PATH" FAKE_DOCKER_OUT="$WORK"
assert "exchange-down: removes the key an up never took" [ ! -e "$WORK/state-exchange-down-state-check/vars/exchanged_key" ]

# A credential set as an input or in the environment wins, and nothing is exchanged.
for case in "token-input:INPUT_TOKEN=$FAKE_TOKEN:token" "license-input:INPUT_LICENSE=$FAKE_LICENSE:license" \
  "token-env:RYSTIC_TOKEN=$FAKE_TOKEN:token" "license-env:RYSTIC_LICENSE=$FAKE_LICENSE:license"; do
  name=${case%%:*} rest=${case#*:}
  set_var=${rest%:*} want=${rest##*:}
  printf '%s\n' "200 - {\"token\":\"$EX_KEY\"}" >"$WORK/exchange-script"
  rm -f "$WORK/exchange-auth" "$WORK/stdin"
  run_case "wins-$name" "$STACK" "${EX_OIDC[@]}" "$set_var"
  assert "wins-$name: check passes" [ "$rc" = 0 ]
  assert "wins-$name: saves the $want credential" grep -qx "$want" "$WORK/state-wins-$name/vars/credential"
  STATE_OF=wins-$name SUB='login' run_case "wins-$name-login" "${EX_OIDC[@]}" "$set_var" PATH="$WORK/fakebin:$PATH" FAKE_DOCKER_OUT="$WORK"
  assert "wins-$name: logs in as $want" grep -q -- "-u $want" "$WORK/login-args"
  assert "wins-$name: exchanges nothing" [ "$(posts)" = 0 ]
done
assert "wins-license-env: logs in with the variable's license" [ "$(cat "$WORK/stdin")" = "$FAKE_LICENSE" ]
run_case env-token-masked "$STACK" RYSTIC_TOKEN="$FAKE_TOKEN"
assert "env-token-masked: masked" grep -qxF "::add-mask::$FAKE_TOKEN" <<<"$out"
expect_fail env-token-bad 'RYSTIC_TOKEN is not a Rystic API key' "$STACK" RYSTIC_TOKEN=rys_tooshort-env-secret
never_echoes env-token-bad rys_tooshort-env-secret
# An input wins over the other credential's variable, which is then no "both".
expect_ok input-over-env "$STACK" INPUT_LICENSE="$FAKE_LICENSE" RYSTIC_TOKEN="$FAKE_TOKEN"
assert "input-over-env: the license input" grep -qx license "$WORK/state-input-over-env/vars/credential"
expect_fail env-both 'set license or token, not both' "$STACK" RYSTIC_LICENSE="$FAKE_LICENSE" RYSTIC_TOKEN="$FAKE_TOKEN"

# A refusal fails login with the exchange's own sentence; not_linked names the link page too.
exchange_case exchange-not-linked '403 - {"error":"not_linked","link_url":"https://www.rystic.ai/github/connect","message":"This Shipyard installation is not linked to a Rystic organization."}'
assert "exchange-not-linked: fails" [ "$rc" != 0 ]
assert "exchange-not-linked: prints the message" grep -qF 'This Shipyard installation is not linked to a Rystic organization.' <<<"$out"
assert "exchange-not-linked: prints the link URL" grep -qF 'https://www.rystic.ai/github/connect' <<<"$out"
assert "exchange-not-linked: logs nothing in" [ ! -e "$WORK/login-args" ]
assert "exchange-not-linked: saves no key" [ ! -e "$WORK/state-exchange-not-linked-check/vars/exchanged_key" ]
never_echoes "exchange-not-linked: OIDC token" "$EX_JWT"
# A repository the installation does not cover is added to it in GitHub's settings.
exchange_case exchange-repo-not-installed '403 - {"error":"repo_not_installed","message":"Shipyard is not installed on acme/web."}' GITHUB_REPOSITORY_OWNER=acme
assert "exchange-repo-not-installed: fails" [ "$rc" != 0 ]
assert "exchange-repo-not-installed: prints the message" grep -qF 'Shipyard is not installed on acme/web.' <<<"$out"
assert "exchange-repo-not-installed: says where to add the repository" grep -qF 'https://github.com/settings/installations' <<<"$out"
assert "exchange-repo-not-installed: and for the organization" grep -qF 'https://github.com/organizations/acme/settings/installations' <<<"$out"
assert "exchange-repo-not-installed: asks once" [ "$(posts)" = 1 ]
exchange_case exchange-long-message "403 - {\"error\":\"repo_not_installed\",\"message\":\"$(printf 'x%.0s' $(seq 600))\"}" GITHUB_REPOSITORY_OWNER=acme
assert "exchange-long-message: keeps the way to fix it after a long message" grep -qF 'https://github.com/organizations/acme/settings/installations' <<<"$out"
for case in '401:invalid_token:The token is expired.' '403:event_refused:Runs started by workflow_run cannot use Rystic.' \
  '403:installation_suspended:The Shipyard installation is suspended.' '402:plan:Your plan does not include CI use.' \
  '400:bad_request:The request had no token.'; do
  IFS=: read -r status code msg <<<"$case"
  exchange_case "exchange-$code" "$status - {\"error\":\"$code\",\"message\":\"$msg\"}"
  assert "exchange-$code: fails" [ "$rc" != 0 ]
  assert "exchange-$code: prints the message" grep -qF "$msg" <<<"$out"
  assert "exchange-$code: asks once" [ "$(posts)" = 1 ]
done
# No text the exchange sends starts a line of its own, where the runner would read it as a command.
for field in error message link_url; do
  exchange_case "exchange-lines-$field" "403 - $(jq -cn --arg f "$field" '{error: "not_linked", message: "m", link_url: "https://x"} + {($f): "one\n::warning::injected"}')"
  assert "exchange-lines-$field: fails" [ "$rc" != 0 ]
  assert "exchange-lines-$field: starts no line" bash -c '! grep -q "^::warning::injected" <<<"$1"' _ "$out"
done
for field in org expires_at; do
  exchange_case "exchange-lines-$field" "200 - $(jq -cn --arg k "$EX_KEY" --arg f "$field" '{token: $k} + {($f): "one\n::warning::injected"}')"
  assert "exchange-lines-$field: passes" [ "$rc" = 0 ]
  assert "exchange-lines-$field: starts no line" bash -c '! grep -q "^::warning::injected" <<<"$1"' _ "$out"
done

# 429 waits Retry-After and asks once more; 503 asks again after a short wait.
exchange_case exchange-429-then-ok "429 1 {\"error\":\"rate_limited\",\"message\":\"Slow down.\"}
200 - {\"token\":\"$EX_KEY\"}"
assert "exchange-429-then-ok: passes" [ "$rc" = 0 ]
assert "exchange-429-then-ok: asked twice" [ "$(posts)" = 2 ]
assert "exchange-429-then-ok: after Retry-After" [ "$(sleeps)" = 1 ]
# Retry-After as seconds, missing, past the 30 s cap, a date, or too long to read.
for case in '0:0' '-:5' '999:30' 'Wed,_21_Oct_2015_07:28:00_GMT:30' '99999999999999999999:30'; do
  retry=${case%:*} want=${case##*:}
  retry=${retry//_/ }
  exchange_case "exchange-retry-after-$want" "429 ${retry// /_} {\"error\":\"rate_limited\"}
200 - {\"token\":\"$EX_KEY\"}"
  assert "exchange-retry-after ${retry}: waits $want s" bash -c '[ "$1" = 0 ] && [ "$2" = "$3" ]' _ "$rc" "$(sleeps)" "$want"
done
exchange_case exchange-429-twice '429 1 {"error":"rate_limited","message":"Too many exchanges for this installation."}
429 1 {"error":"rate_limited","message":"Too many exchanges for this installation."}
200 - {}'
assert "exchange-429-twice: fails" [ "$rc" != 0 ]
assert "exchange-429-twice: asked twice, not more" [ "$(posts)" = 2 ]
assert "exchange-429-twice: prints the message" grep -qF 'Too many exchanges for this installation.' <<<"$out"
exchange_case exchange-503-then-ok "503 - {\"error\":\"unavailable\"}
200 - {\"token\":\"$EX_KEY\"}"
assert "exchange-503-then-ok: passes" [ "$rc" = 0 ]
assert "exchange-503-then-ok: asked twice" [ "$(posts)" = 2 ]
exchange_case exchange-500 '500 - {"error":"internal"}
200 - {}'
assert "exchange-500: asks once" [ "$(posts)" = 1 ]
assert "exchange-500: says it failed, not that it refused" bash -c 'grep -qF "failed (HTTP 500)" <<<"$1" && ! grep -q refused <<<"$1"' _ "$out"
exchange_case exchange-502 '502 - <html>
502 - <html>
502 - <html>
200 - {}'
assert "exchange-502: asks three times" bash -c '[ "$1" = 3 ] && [ "$2" = "2 4" ]' _ "$(posts)" "$(sleeps)"
assert "exchange-502: says it failed, and to try again" grep -qF 'failed (HTTP 502): the exchange is unavailable. Try the run again' <<<"$out"
exchange_case exchange-502-then-ok "502 - <html>Bad Gateway</html>
504 - <html>Gateway Timeout</html>
200 - {\"token\":\"$EX_KEY\"}"
assert "exchange-502-then-ok: a proxy's 502 and 504 are asked again too" bash -c '[ "$1" = 0 ] && [ "$2" = 3 ]' _ "$rc" "$(posts)"
exchange_case exchange-503 '503 - {"error":"unavailable"}
503 - {"error":"unavailable"}
503 - {"error":"unavailable"}
200 - {}'
assert "exchange-503: fails" [ "$rc" != 0 ]
assert "exchange-503: asked three times" [ "$(posts)" = 3 ]
assert "exchange-503: waits 2 s, then 4 s" [ "$(sleeps)" = "2 4" ]
assert "exchange-503: says to try again" grep -qF 'the exchange is unavailable. Try the run again' <<<"$out"
assert "exchange-503: calls it no refusal" bash -c '! grep -q refused <<<"$1"' _ "$out"
exchange_case exchange-404 '404 - Not Found'
assert "exchange-404: fails" [ "$rc" != 0 ]
assert "exchange-404: names the status" grep -qF 'HTTP 404' <<<"$out"
exchange_case exchange-no-key '200 - {"expires_at":"x"}'
assert "exchange-no-key: fails" [ "$rc" != 0 ]
assert "exchange-no-key: says no key came back" grep -qF 'no key' <<<"$out"
assert "exchange-no-key: logs nothing in" [ ! -e "$WORK/login-args" ]
assert "exchange-no-key: masks nothing short" no_short_masks
exchange_case exchange-unreachable '200 - {}' RYSTIC_EXCHANGE_URL="http://127.0.0.1:$CLOSED/api/github/exchange"
assert "exchange-unreachable: fails" [ "$rc" != 0 ]
assert "exchange-unreachable: says it could not reach it" grep -qF "could not reach http://127.0.0.1:$CLOSED/api/github/exchange" <<<"$out"
assert "exchange-unreachable: asked three times" [ "$(sleeps)" = "2 4" ]
OIDC_EMPTY=1 exchange_case exchange-no-oidc "200 - {\"token\":\"$EX_KEY\"}"
assert "exchange-no-oidc: fails" [ "$rc" != 0 ]
assert "exchange-no-oidc: says GitHub gave no token" grep -qF 'GitHub gave the job no OIDC token' <<<"$out"
assert "exchange-no-oidc: exchanges nothing" [ "$(posts)" = 0 ]
# The copy of the test's output post sends never holds the credential: the
# exchanged key, the token input, or the license in any form check masks.
# post_flow NAME CHECK-VARS... -- STEP-VARS...: check, login, up, test, down,
# report and post in one state, then the body Shipyard got is $WORK/shipyard-body.
post_flow() {
  local name=$1 check=() step=()
  shift
  while [ "$1" != -- ]; do check+=("$1"); shift; done
  shift
  step=("$@")
  printf '%s' 200 >"$WORK/shipyard-status"
  printf '%s' '{"check_run_url":"u"}' >"$WORK/shipyard-answer"
  rm -f "$WORK/shipyard-body"
  run_case "$name" "$STACK" INPUT_POST_RESULTS=true "${check[@]}"
  local sub
  for sub in login up test down; do
    STATE_OF=$name SUB=$sub run_case "$name-$sub" PATH="$WORK/sleepbin:$WORK/fakebin:$PATH" FAKE_DOCKER_OUT="$WORK" INPUT_RUN= "${step[@]}"
  done
  STATE_OF=$name SUB='report' run_case "$name-report" "${OK_STEPS[@]}" OUTCOME_RUN=success
  STATE_OF=$name SUB='post' run_case "$name-post" "${OIDC[@]}" "${step[@]}"
}
printf '%s\n' "200 - {\"token\":\"$EX_KEY\"}" >"$WORK/exchange-script"
printf 0 >"$WORK/exchange-oidc-empty"
post_flow redact-exchanged INPUT_RUN="echo \"calling with $EX_KEY now\"" "${EX_OIDC[@]}" -- "${EX_OIDC[@]}"
assert "redact-exchanged: posted" [ -f "$WORK/shipyard-body" ]
assert "redact-exchanged: the key is not sent" jq -e --arg k "$EX_KEY" '(.log_tail | contains($k) | not) and (.log_tail | contains("calling with *** now"))' "$WORK/shipyard-body"
assert "redact-exchanged: post removes the key" [ ! -e "$WORK/state-redact-exchanged/vars/exchanged_key" ]
post_flow redact-token INPUT_RUN="echo \"calling with $FAKE_TOKEN now\"" INPUT_TOKEN="$FAKE_TOKEN" -- INPUT_TOKEN="$FAKE_TOKEN"
assert "redact-token: the token input is not sent" jq -e --arg k "$FAKE_TOKEN" '(.log_tail | contains($k) | not) and (.log_tail | contains("calling with *** now"))' "$WORK/shipyard-body"
# A token wrapped over lines, which check joins, goes joined too.
WRAPPED_TOKEN=$(printf '%s' "$FAKE_TOKEN" | fold -w 20)
post_flow redact-token-wrapped INPUT_RUN="echo \"calling with $FAKE_TOKEN now\"" INPUT_TOKEN="$WRAPPED_TOKEN" -- INPUT_TOKEN="$WRAPPED_TOKEN"
assert "redact-token-wrapped: the joined token is not sent" jq -e '.log_tail == "calling with *** now\n"' "$WORK/shipyard-body"
post_flow redact-license INPUT_RUN="echo 'license $FAKE_LICENSE sig c2lnbmF0dXJlLXNlY3JldA b64 $FAKE_LICENSE_B64'" INPUT_LICENSE="$WRAPPED_B64" -- INPUT_LICENSE="$WRAPPED_B64"
assert "redact-license: no form of the license input is sent" jq -e '.log_tail == "license *** sig *** b64 ***\n"' "$WORK/shipyard-body"
# The post step is given the inputs, so it knows what to leave out.
assert "action.yml: post gets the license and token inputs" bash -c \
  'awk "/rystic-action.sh\" post/ { f = 1 } f" "$1" | grep -qF "INPUT_LICENSE: \${{ inputs.license }}" &&
   awk "/rystic-action.sh\" post/ { f = 1 } f" "$1" | grep -qF "INPUT_TOKEN: \${{ inputs.token }}"' _ "$ROOT/action.yml"

# The exchange runs where a stack-file needs no Docker login too, so up still gets a key.
mkdir -p "$WORK/nodocker"
for tool in bash env cat sed tr base64 mkdir rm dirname basename jq curl awk grep head ls sleep date od chmod; do ln -sf "$(command -v "$tool")" "$WORK/nodocker/$tool"; done
printf '%s\n' "200 - {\"token\":\"$EX_KEY\"}" >"$WORK/exchange-script"
printf 0 >"$WORK/exchange-oidc-empty"
run_case exchange-nodocker-check "$STACK" "${EX_OIDC[@]}"
STATE_OF=exchange-nodocker-check SUB='login' run_case exchange-nodocker "${EX_OIDC[@]}" PATH="$WORK/nodocker"
assert "exchange-nodocker: passes" [ "$rc" = 0 ]
assert "exchange-nodocker: saves the key" [ "$(cat "$WORK/state-exchange-nodocker-check/vars/exchanged_key")" = "$EX_KEY" ]

# --- a prerelease build, from the App's builds route -------------------------------------
# A fake GitHub OIDC endpoint, builds route and store. The route answers a file
# $WORK/builds/<version>/<file> holds with a redirect to the store on another
# host name, a version whose directory holds GONE with 410 and GONE's text, and
# anything else with 404. Each request's Authorization goes to builds-requests.
cat >"$WORK/fake-builds.py" <<'PY'
import json, os, sys, http.server, socketserver, urllib.parse
port, work = int(sys.argv[1]), sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def answer(self, status, body, headers=()):
        self.send_response(status)
        for k, v in headers: self.send_header(k, v)
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def record(self, what):
        with open(work + "/builds-requests", "a") as f:
            f.write("%s %s %s\n" % (what, self.headers.get("Authorization", "none"), self.path))
    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        if u.path == "/token":
            with open(work + "/builds-oidc-request", "w") as f:
                f.write(self.headers.get("Authorization", "") + "\n" + u.query + "\n")
            return self.answer(200, json.dumps({"value": "pre-oidc-header.pre-oidc-claims.pre-oidc-signature"}).encode())
        if u.path.startswith("/v1/dev-builds/"):
            self.record("route")
            version, _, name = u.path[len("/v1/dev-builds/"):].partition("/")
            d = os.path.join(work, "builds", version)
            if os.path.exists(os.path.join(d, "GONE")):
                return self.answer(410, open(os.path.join(d, "GONE"), "rb").read())
            if not os.path.isfile(os.path.join(d, name)):
                return self.answer(404, ("rystic version %s does not exist" % version).encode())
            return self.answer(302, b"", [("Location", "http://localhost:%d/store/%s/%s?sig=x" % (port, version, name))])
        if u.path.startswith("/store/"):
            self.record("store")
            return self.answer(200, open(os.path.join(work, "builds", u.path[len("/store/"):]), "rb").read())
        self.answer(404, b"")
socketserver.TCPServer.allow_reuse_address = True
socketserver.TCPServer(("127.0.0.1", port), H).serve_forever()
PY
BUILDS_PORT=$(free_port)
python3 "$WORK/fake-builds.py" "$BUILDS_PORT" "$WORK" >/dev/null 2>&1 &
BUILDS_PID=$!
trap 'rm -rf "$WORK"; kill ${SERVER_PID:-} ${SHIPYARD_PID:-} ${EXCHANGE_PID:-} ${BUILDS_PID:-} 2>/dev/null' EXIT
for _ in $(seq 50); do curl -fsS -o /dev/null "http://127.0.0.1:$BUILDS_PORT/token" 2>/dev/null && break; sleep 0.1; done
PRE_OIDC=(ACTIONS_ID_TOKEN_REQUEST_URL="http://127.0.0.1:$BUILDS_PORT/token?api-version=2.0" ACTIONS_ID_TOKEN_REQUEST_TOKEN=pre-request-token-9012
  RYSTIC_BUILDS_URL="http://127.0.0.1:$BUILDS_PORT/v1/dev-builds")
PRE_JWT=pre-oidc-header.pre-oidc-claims.pre-oidc-signature
PRE_COMMIT=24d20b7446ab0123456789abcdef0123456789ab
sha256_of() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | awk '{ print $1 }'; }
# build_publish VERSION SIMULATOR...: writes VERSION's CLI, an image file for
# each simulator, and the manifest listing them with their sha256.
build_publish() {
  local v=$1 d=$WORK/builds/$1 sim files sims
  shift
  rm -rf "$d" && mkdir -p "$d/images"
  printf '%s\n' '#!/usr/bin/env bash' \
    "case \"\$*\" in" \
    "  --version) echo 'rystic $v (${PRE_COMMIT:0:12})'; echo 'go1.26 linux/amd64' ;;" \
    "  'version --json') echo '{\"ok\":true,\"data\":{\"cli\":{\"version\":\"$v\",\"commit\":\"$PRE_COMMIT\",\"date\":\"2026-11-22\"},\"twins\":[]}}' ;;" \
    "  *) exec \"\$FAKE_PRE_RYSTIC\" \"\$@\" ;;" \
    "esac" >"$d/rystic"
  files=$(jq -n --arg sha "$(sha256_of "$d/rystic")" --argjson size "$(wc -c <"$d/rystic")" '[{name: "rystic", sha256: $sha, size: $size}]')
  sims='[]'
  for sim in "$@"; do
    printf 'image of %s\n' "$sim" | gzip -n >"$d/images/$sim.tar.gz"
    files=$(jq --arg n "images/$sim.tar.gz" --arg sha "$(sha256_of "$d/images/$sim.tar.gz")" '. + [{name: $n, sha256: $sha, size: 1}]' <<<"$files")
    sims=$(jq --arg n "$sim" --arg i "rystic-dev/$sim:$v" --arg f "images/$sim.tar.gz" '. + [{name: $n, image: $i, file: $f}]' <<<"$sims")
  done
  jq -n --arg v "$v" --arg c "$PRE_COMMIT" --argjson files "$files" --argjson sims "$sims" \
    '{version: $v, commit: $c, published: "2026-11-22T21:42:00Z", files: $files, simulators: $sims}' >"$d/manifest.json"
}
# A rystic compose whose config names a stripe and a resend simulator and an
# app, recording every call; and a docker that records its calls.
mkdir -p "$WORK/fakepre"
printf '%s\n' '#!/usr/bin/env bash' \
  'echo "$*" >>"$FAKE_OUT/rystic-args"' \
  'case " $* " in' \
  '  *" config --format json "*) cat "$FAKE_OUT/config.json" ;;' \
  'esac' >"$WORK/fakepre/rystic"
printf '%s\n' '#!/usr/bin/env bash' 'echo "$*" >>"$FAKE_OUT/docker-args"' \
  '[ "$1 ${2:-}" != "load -i" ] || cp "$3" "$FAKE_OUT/loaded.tar.gz"' \
  '[ -z "${FAKE_DOCKER_LOAD_EMPTY:-}" ] || [ "$1 ${2:-}" != "image inspect" ] || exit 1' >"$WORK/fakepre/docker"
chmod +x "$WORK/fakepre/rystic" "$WORK/fakepre/docker"
mkdir -p "$WORK/pre"
cat >"$WORK/pre/config.json" <<'JSON'
{"name": "p", "services": {
  "pay": {"image": "registry.rystic.ai/stripe-twin:0.0.33", "labels": {"ai.rystic.product": "stripe-twin", "ai.rystic.service": "pay"}},
  "pay-eu": {"image": "registry.rystic.ai/stripe-twin:0.0.31", "labels": {"ai.rystic.product": "stripe-twin", "ai.rystic.service": "pay-eu"}},
  "mail": {"image": "registry.rystic.ai/resend-twin:0.0.9", "labels": {"ai.rystic.product": "resend-twin", "ai.rystic.service": "mail"}},
  "web": {"image": "p-web", "build": {"context": "."}}}}
JSON
PRE_OUT=FAKE_OUT=$WORK/pre
PRE_PATH=(PATH="$WORK/fakepre:$PATH" FAKE_PRE_RYSTIC="$WORK/fakepre/rystic" "$PRE_OUT")
# pre_case NAME VERSION VAR=VALUE...: check, with rystic compose, then install.
pre_case() {
  local name=$1 v=$2
  shift 2
  rm -f "$WORK/builds-requests" "$WORK/builds-oidc-request" "$WORK/pre/"*args "$WORK/pre/loaded.tar.gz"
  run_case "$name-check" "$T" "$APP" INPUT_RYSTIC_VERSION="$v"
  STATE_OF=$name-check SUB='install' run_case "$name" "$@"
}
# route_auth WHERE: each request to the route or the store, its Authorization then its path.
route_auth() { awk -v w="$1" '$1 == w { sub(/^[^ ]+ /, ""); print }' "$WORK/builds-requests" 2>/dev/null; }

build_publish "$PRE_V" stripe mongo
pre_case pre-install "$PRE_V" "${PRE_OIDC[@]}"
PRE_STATE=$WORK/state-pre-install-check
assert "pre-install: passes" [ "$rc" = 0 ]
assert "pre-install: saves how long the install took" grep -qE '^[0-9]+$' "$PRE_STATE/vars/install_ms"
assert "pre-install: installs the build's CLI" cmp -s "$WORK/builds/$PRE_V/rystic" "$PRE_STATE/bin/rystic"
assert "pre-install: executable" [ -x "$PRE_STATE/bin/rystic" ]
assert "pre-install: the log shows its version and commit" grep -qF "rystic $PRE_V (24d20b7446ab)" <<<"$out"
assert "pre-install: asks GitHub with the request token" grep -qx 'bearer pre-request-token-9012' "$WORK/builds-oidc-request"
assert "pre-install: for the App's audience" grep -qiF 'audience=https%3A%2F%2Fapp.rystic.ai' "$WORK/builds-oidc-request"
assert "pre-install: the manifest, then the CLI, from the route with the token" [ "$(route_auth route)" = "Bearer $PRE_JWT /v1/dev-builds/$PRE_V/manifest.json
Bearer $PRE_JWT /v1/dev-builds/$PRE_V/rystic" ]
assert "pre-install: the store gets no token" [ "$(route_auth store | awk '{ print $1 }' | sort -u)" = none ]
assert "pre-install: masks the token" grep -qx "::add-mask::$PRE_JWT" <<<"$out"
never_echoes "pre-install: OIDC token" "$PRE_JWT"
never_echoes "pre-install: request token" pre-request-token-9012
assert "pre-install: saves the CLI's version and commit for post" jq -e --arg v "$PRE_V" --arg c "$PRE_COMMIT" '. == {version: $v, commit: $c}' "$PRE_STATE/vars/cli"

build_publish 0.0.0-dev.202611010000.g000000000000
pre_case pre-unknown 0.0.0-dev.202611222142.gffffffffffff "${PRE_OIDC[@]}"
assert "pre-unknown: fails" [ "$rc" != 0 ]
assert "pre-unknown: says the version does not exist, as for any version" grep -qxF '::error title=rystic-action::rystic version 0.0.0-dev.202611222142.gffffffffffff does not exist' <<<"$out"
assert "pre-unknown: installs nothing" [ ! -e "$WORK/state-pre-unknown-check/bin/rystic" ]
build_publish 0.0.0-dev.202611010000.g111111111111
printf 'dev build 0.0.0-dev.202611010000.g111111111111 expired on 2026-11-04' >"$WORK/builds/0.0.0-dev.202611010000.g111111111111/GONE"
pre_case pre-expired 0.0.0-dev.202611010000.g111111111111 "${PRE_OIDC[@]}"
assert "pre-expired: fails with the App's message" grep -qxF '::error title=rystic-action::dev build 0.0.0-dev.202611010000.g111111111111 expired on 2026-11-04' <<<"$out"
printf '{"error":"dev build 0.0.0-dev.202611010000.g111111111111 expired on 2026-11-04"}' >"$WORK/builds/0.0.0-dev.202611010000.g111111111111/GONE"
pre_case pre-expired-json 0.0.0-dev.202611010000.g111111111111 "${PRE_OIDC[@]}"
assert "pre-expired-json: fails with the App's message" grep -qxF '::error title=rystic-action::dev build 0.0.0-dev.202611010000.g111111111111 expired on 2026-11-04' <<<"$out"
# A version whose manifest is there but whose CLI is not names the missing file.
mv "$WORK/builds/$PRE_V/rystic" "$WORK/cli.keep"
pre_case pre-cli-gone "$PRE_V" "${PRE_OIDC[@]}"
mv "$WORK/cli.keep" "$WORK/builds/$PRE_V/rystic"
assert "pre-cli-gone: fails naming the file" grep -qxF "::error title=rystic-action::rystic $PRE_V has no rystic" <<<"$out"
pre_case pre-no-oidc "$PRE_V" RYSTIC_BUILDS_URL="http://127.0.0.1:$BUILDS_PORT/v1/dev-builds"
assert "pre-no-oidc: fails" [ "$rc" != 0 ]
assert "pre-no-oidc: says what to grant" grep -qF 'permissions: id-token: write' <<<"$out"
assert "pre-no-oidc: asks the route nothing" [ ! -e "$WORK/builds-requests" ]
pre_case pre-unreachable "$PRE_V" "${PRE_OIDC[@]}" RYSTIC_BUILDS_URL="http://127.0.0.1:$CLOSED/v1/dev-builds"
assert "pre-unreachable: fails" [ "$rc" != 0 ]
assert "pre-unreachable: says it could not reach the route" grep -qF "could not reach http://127.0.0.1:$CLOSED/v1/dev-builds" <<<"$out"
# A CLI that is not the one the manifest lists is never installed.
cp -R "$WORK/builds/$PRE_V" "$WORK/builds/0.0.0-dev.202611222142.g222222222222"
jq '.version = "0.0.0-dev.202611222142.g222222222222"' "$WORK/builds/$PRE_V/manifest.json" >"$WORK/builds/0.0.0-dev.202611222142.g222222222222/manifest.json"
echo tampered >>"$WORK/builds/0.0.0-dev.202611222142.g222222222222/rystic"
pre_case pre-bad-sha 0.0.0-dev.202611222142.g222222222222 "${PRE_OIDC[@]}"
assert "pre-bad-sha: fails" [ "$rc" != 0 ]
assert "pre-bad-sha: says it does not match" grep -qF 'does not match the sha256' <<<"$out"
assert "pre-bad-sha: installs nothing" [ ! -e "$WORK/state-pre-bad-sha-check/bin/rystic" ]
# A manifest for another version is refused.
jq '.version = "0.0.0-dev.202611222142.g333333333333"' "$WORK/builds/$PRE_V/manifest.json" >"$WORK/m.json"
mkdir -p "$WORK/builds/0.0.0-dev.202611222142.g444444444444" && cp "$WORK/m.json" "$WORK/builds/0.0.0-dev.202611222142.g444444444444/manifest.json"
pre_case pre-wrong-manifest 0.0.0-dev.202611222142.g444444444444 "${PRE_OIDC[@]}"
assert "pre-wrong-manifest: fails" grep -qF 'the manifest of rystic 0.0.0-dev.202611222142.g444444444444 could not be read' <<<"$out"
assert "pre-wrong-manifest: installs nothing" [ ! -e "$WORK/state-pre-wrong-manifest-check/bin/rystic" ]

# up loads each simulator image the build lists that the stack runs, tagged
# as the image rystic compose starts, then starts the stack by tag.
STATE_OF=pre-install-check SUB='up' run_case pre-up "$T" "${PRE_OIDC[@]}" "${PRE_PATH[@]}"
assert "pre-up: passes" [ "$rc" = 0 ]
assert "pre-up: reads the images rystic compose starts, by tag" grep -qx 'compose --frozen --no-digest config --format json' "$WORK/pre/rystic-args"
assert "pre-up: starts the stack by tag" grep -qx 'compose --frozen --no-digest up -d --build --wait-timeout 5' "$WORK/pre/rystic-args"
assert "pre-up: config before up" [ "$(head -n 1 "$WORK/pre/rystic-args")" = 'compose --frozen --no-digest config --format json' ]
assert "pre-up: loads the stripe image" cmp -s "$WORK/builds/$PRE_V/images/stripe.tar.gz" "$WORK/pre/loaded.tar.gz"
assert "pre-up: tags it as each stripe service's image" bash -c 'grep -qx "tag rystic-dev/stripe:$2 registry.rystic.ai/stripe-twin:0.0.33" "$1" &&
  grep -qx "tag rystic-dev/stripe:$2 registry.rystic.ai/stripe-twin:0.0.31" "$1"' _ "$WORK/pre/docker-args" "$PRE_V"
assert "pre-up: loads one image" [ "$(grep -c '^load ' "$WORK/pre/docker-args")" = 1 ]
assert "pre-up: fetches no image the stack does not run" bash -c '! grep -q mongo "$1"' _ "$WORK/builds-requests"
assert "pre-up: the store gets no token" [ "$(route_auth store | awk '{ print $1 }' | sort -u)" = none ]
assert "pre-up: says what it loaded" grep -qF "registry.rystic.ai/stripe-twin:0.0.33" <<<"$out"
never_echoes "pre-up: OIDC token" "$PRE_JWT"
# down removes the tags up made, so a runner that stays up never starts the image for a release.
rm -f "$WORK/pre/"*args
STATE_OF=pre-install-check SUB='down' run_case pre-down "${PRE_PATH[@]}"
assert "pre-down: untags each image up tagged" bash -c 'for t in registry.rystic.ai/stripe-twin:0.0.33 registry.rystic.ai/stripe-twin:0.0.31 "rystic-dev/stripe:$2"; do
  grep -qx "rmi $t" "$1" || exit 1; done' _ "$WORK/pre/docker-args" "$PRE_V"
assert "pre-down: once" [ ! -e "$PRE_STATE/prerelease/tags" ]
# An image file that does not match the manifest is never loaded.
cp -R "$WORK/state-pre-install-check" "$WORK/state-pre-up-bad-check"
echo tampered | gzip -n >>"$WORK/builds/$PRE_V/images/stripe.tar.gz"
rm -f "$WORK/pre/"*args
STATE_OF=pre-up-bad-check SUB='up' run_case pre-up-bad "$T" "${PRE_OIDC[@]}" "${PRE_PATH[@]}"
assert "pre-up-bad: fails" [ "$rc" != 0 ]
assert "pre-up-bad: says it does not match" grep -qF 'does not match the sha256' <<<"$out"
assert "pre-up-bad: loads nothing" bash -c '! grep -q "^load" "$1" 2>/dev/null' _ "$WORK/pre/docker-args"
assert "pre-up-bad: starts nothing" bash -c '! grep -q " up " "$1"' _ "$WORK/pre/rystic-args"
build_publish "$PRE_V" stripe mongo
# An image file that loads no image of the manifest's tag fails the step.
rm -f "$WORK/pre/"*args
STATE_OF=pre-up-bad-check SUB='up' run_case pre-up-empty "$T" "${PRE_OIDC[@]}" "${PRE_PATH[@]}" FAKE_DOCKER_LOAD_EMPTY=1
assert "pre-up-empty: fails" [ "$rc" != 0 ]
assert "pre-up-empty: names the image it lacks" grep -qF "rystic-dev/stripe:$PRE_V" <<<"$out"
assert "pre-up-empty: starts nothing" bash -c '! grep -q " up " "$1"' _ "$WORK/pre/rystic-args"
# A build that lists no simulator the stack runs still starts it by tag.
jq '.simulators |= map(select(.name != "stripe"))' "$PRE_STATE/prerelease/manifest.json" >"$WORK/state-pre-up-bad-check/prerelease/manifest.json"
rm -f "$WORK/pre/"*args "$WORK/builds-requests"
STATE_OF=pre-up-bad-check SUB='up' run_case pre-up-none "$T" "${PRE_OIDC[@]}" "${PRE_PATH[@]}"
assert "pre-up-none: passes" [ "$rc" = 0 ]
assert "pre-up-none: loads nothing" bash -c '! grep -q "^load" "$1" 2>/dev/null' _ "$WORK/pre/docker-args"
assert "pre-up-none: starts the stack by tag" grep -qx 'compose --frozen --no-digest up -d --build --wait-timeout 5' "$WORK/pre/rystic-args"
# What up cannot read or place fails the step before anything starts.
cp "$WORK/pre/config.json" "$WORK/config.keep"
# pre_up_fails NAME WANT: up in a fresh copy of the installed state fails saying WANT, and starts nothing.
pre_up_fails() {
  rm -rf "$WORK/state-$1-check" "$WORK/pre/"*args && cp -R "$WORK/state-pre-install-check" "$WORK/state-$1-check"
  [ -z "${PRE_MANIFEST:-}" ] || printf '%s' "$PRE_MANIFEST" >"$WORK/state-$1-check/prerelease/manifest.json"
  STATE_OF=$1-check SUB='up' run_case "$1" "$T" "${PRE_OIDC[@]}" "${PRE_PATH[@]}"
  assert "$1: fails" [ "$rc" != 0 ]
  assert "$1: says why" grep -qF -- "$2" <<<"$out"
  assert "$1: starts nothing" bash -c '! grep -q " up " "$1"' _ "$WORK/pre/rystic-args"
}
{ echo 'warning: a line before the JSON'; cat "$WORK/config.keep"; } >"$WORK/pre/config.json"
pre_up_fails pre-up-config-text 'the output of rystic compose config could not be read'
echo '{"services": []}' >"$WORK/pre/config.json"
pre_up_fails pre-up-config-no-services 'the output of rystic compose config could not be read'
: >"$WORK/pre/config.json"
pre_up_fails pre-up-config-empty 'the output of rystic compose config could not be read'
printf ' \n\t\n' >"$WORK/pre/config.json"
pre_up_fails pre-up-config-blank 'the output of rystic compose config could not be read'
cat "$WORK/config.keep" "$WORK/config.keep" >"$WORK/pre/config.json"
pre_up_fails pre-up-config-twice 'the output of rystic compose config could not be read'
jq '.services.pay.image = "registry.rystic.ai/stripe-twin@sha256:0000000000000000000000000000000000000000000000000000000000000000"' "$WORK/config.keep" >"$WORK/pre/config.json"
pre_up_fails pre-up-digest 'pins registry.rystic.ai/stripe-twin@sha256:'
cp "$WORK/config.keep" "$WORK/pre/config.json"
PRE_MANIFEST=$(jq -c '.simulators[0].image = null' "$PRE_STATE/prerelease/manifest.json") pre_up_fails pre-up-manifest-null 'lists a simulator it cannot read'
mv "$WORK/builds/$PRE_V/images/stripe.tar.gz" "$WORK/stripe.keep"
pre_up_fails pre-up-image-gone "rystic $PRE_V has no images/stripe.tar.gz"
mv "$WORK/stripe.keep" "$WORK/builds/$PRE_V/images/stripe.tar.gz"
printf '#!/usr/bin/env bash\necho "$*" >>"$FAKE_OUT/rystic-args"\necho "no such service" >&2\nexit 3\n' >"$WORK/fakepre/rystic-fails"
chmod +x "$WORK/fakepre/rystic-fails"
cp "$WORK/fakepre/rystic" "$WORK/rystic.keep" && cp "$WORK/fakepre/rystic-fails" "$WORK/fakepre/rystic"
pre_up_fails pre-up-config-fails 'rystic compose config failed'
assert "pre-up-config-fails: shows what it said" grep -qF 'no such service' <<<"$out"
# A config that wants a variable only up's env files set gets a placeholder
# for it, config alone; up starts with the job's own environment.
printf '%s\n' '#!/usr/bin/env bash' \
  'echo "$*" >>"$FAKE_OUT/rystic-args"' \
  'case " $* " in' \
  '  *" config --format json "*)' \
  '    for v in ${FAKE_REQUIRED:-}; do' \
  '      [ -n "${!v:-}" ] || { echo "rystic: docker compose config: exit status 1" >&2' \
  '        echo "error while interpolating services.web.command.[]: required variable $v is missing a value: Set $v" >&2; exit 1; }' \
  '    done' \
  '    cat "$FAKE_OUT/config.json" ;;' \
  '  *" up "*) env | grep -E "^(BASE_URL|SIGNING_KEY)=" >>"$FAKE_OUT/up-env" || true ;;' \
  'esac' >"$WORK/fakepre/rystic"
rm -rf "$WORK/state-pre-up-required-check" "$WORK/pre/"*args "$WORK/pre/up-env" && cp -R "$WORK/state-pre-install-check" "$WORK/state-pre-up-required-check"
STATE_OF=pre-up-required-check SUB='up' run_case pre-up-required "$T" "${PRE_OIDC[@]}" "${PRE_PATH[@]}" FAKE_REQUIRED='BASE_URL SIGNING_KEY'
assert "pre-up-required: passes" [ "$rc" = 0 ]
assert "pre-up-required: config once per variable it wants, then once more" [ "$(grep -c ' config --format json$' "$WORK/pre/rystic-args")" = 3 ]
assert "pre-up-required: names each placeholder" bash -c 'grep -qF "BASE_URL" <<<"$1" && grep -qF "SIGNING_KEY" <<<"$1"' _ "$(grep -F 'placeholder' <<<"$out")"
assert "pre-up-required: places the image" grep -qx "tag rystic-dev/stripe:$PRE_V registry.rystic.ai/stripe-twin:0.0.33" "$WORK/pre/docker-args"
assert "pre-up-required: up never gets a placeholder" [ ! -s "$WORK/pre/up-env" ]
# A variable rystic or docker reads itself never gets a placeholder.
for v in RYSTIC_REGISTRY rystic_image_source DOCKER_HOST COMPOSE_PROFILES BUILDKIT_PROGRESS BUILDX_BUILDER HTTPS_PROXY no_proxy; do
  rm -rf "$WORK/state-pre-up-refused-check" "$WORK/pre/"*args && cp -R "$WORK/state-pre-install-check" "$WORK/state-pre-up-refused-check"
  STATE_OF=pre-up-refused-check SUB='up' run_case "pre-up-refused $v" "$T" "${PRE_OIDC[@]}" "${PRE_PATH[@]}" FAKE_REQUIRED="$v"
  assert "pre-up-refused $v: fails as before" grep -qF 'rystic compose config failed' <<<"$out"
  assert "pre-up-refused $v: no placeholder" bash -c '! grep -qF placeholder <<<"$1"' _ "$out"
done
# What a failed config printed never reaches the JSON read.
cp "$WORK/fakepre/rystic" "$WORK/rystic-required.keep"
printf '%s\n' '#!/usr/bin/env bash' \
  'echo "$*" >>"$FAKE_OUT/rystic-args"' \
  'case " $* " in' \
  '  *" config --format json "*) [ -n "${BASE_URL:-}" ] || { echo "warning: a line on stdout"; echo "required variable BASE_URL is missing a value" >&2; exit 1; }' \
  '    cat "$FAKE_OUT/config.json" ;;' \
  'esac' >"$WORK/fakepre/rystic"
rm -rf "$WORK/state-pre-up-stdout-check" "$WORK/pre/"*args && cp -R "$WORK/state-pre-install-check" "$WORK/state-pre-up-stdout-check"
STATE_OF=pre-up-stdout-check SUB='up' run_case pre-up-stdout "$T" "${PRE_OIDC[@]}" "${PRE_PATH[@]}" FAKE_REQUIRED=BASE_URL
assert "pre-up-stdout: passes" [ "$rc" = 0 ]
cp "$WORK/rystic-required.keep" "$WORK/fakepre/rystic"
# An image ref that holds a placeholder is never tagged.
jq '.services.pay.image = "rystic-placeholder/stripe-twin:0.0.33"' "$WORK/config.keep" >"$WORK/pre/config.json"
rm -rf "$WORK/state-pre-up-ref-check" "$WORK/pre/"*args && cp -R "$WORK/state-pre-install-check" "$WORK/state-pre-up-ref-check"
STATE_OF=pre-up-ref-check SUB='up' run_case pre-up-ref "$T" "${PRE_OIDC[@]}" "${PRE_PATH[@]}" FAKE_REQUIRED=BASE_URL
assert "pre-up-ref: fails" [ "$rc" != 0 ]
assert "pre-up-ref: names the placeholder" grep -qF 'rystic-placeholder/stripe-twin:0.0.33' <<<"$out"
assert "pre-up-ref: tags nothing" bash -c '! grep -q "^tag " "$1" 2>/dev/null' _ "$WORK/pre/docker-args"
cp "$WORK/config.keep" "$WORK/pre/config.json"
# A variable config still wants with its placeholder set fails as before.
printf '#!/usr/bin/env bash\necho "$*" >>"$FAKE_OUT/rystic-args"\necho "required variable BASE_URL is missing a value" >&2\nexit 1\n' >"$WORK/fakepre/rystic"
pre_up_fails pre-up-required-repeats 'rystic compose config failed'
assert "pre-up-required-repeats: asks config twice, no more" [ "$(grep -c ' config --format json$' "$WORK/pre/rystic-args")" = 2 ]
printf '#!/usr/bin/env bash\necho "$*" >>"$FAKE_OUT/rystic-args"\necho "required variable V$(wc -l <"$FAKE_OUT/rystic-args" | tr -d " ") is missing a value" >&2\nexit 1\n' >"$WORK/fakepre/rystic"
pre_up_fails pre-up-required-cap 'rystic compose config failed'
assert "pre-up-required-cap: stops at the cap" [ "$(grep -c ' config --format json$' "$WORK/pre/rystic-args")" = 33 ]
cp "$WORK/rystic.keep" "$WORK/fakepre/rystic"
# With a stack-file or compose-file, a prerelease CLI runs released simulators, and says so.
expect_ok pre-stack-file "$L" "$STACK" INPUT_RYSTIC_VERSION=$PRE_V
assert "pre-stack-file: says the simulators are released ones" grep -qF '::notice title=rystic-action::with a stack-file, the simulators run their released images' <<<"$out"

# A release's up is as before: no config call, digests pinned.
run_case pre-release-check "$T" "$APP"
rm -f "$WORK/pre/"*args
STATE_OF=pre-release-check SUB='up' run_case pre-up-release "$T" "${PRE_PATH[@]}"
assert "pre-up-release: passes" [ "$rc" = 0 ]
assert "pre-up-release: runs only rystic compose --frozen up" [ "$(cat "$WORK/pre/rystic-args")" = 'compose --frozen up -d --build --wait-timeout 5' ]

# post sends the CLI's version and commit install saved, and nothing when it saved none.
cp "$PRE_STATE/vars/cli" "$WORK/state-post-check/vars/cli"
post_case post-cli 200 '{"check_run_url":"u"}' "${OIDC[@]}"
assert "post-cli: sends the CLI's version and commit" jq -e --arg v "$PRE_V" --arg c "$PRE_COMMIT" '.cli == {version: $v, commit: $c}' "$WORK/shipyard-body"
rm -f "$WORK/state-post-check/vars/cli"
post_case post-no-cli 200 '{"check_run_url":"u"}' "${OIDC[@]}"
assert "post-no-cli: sends no cli" jq -e 'has("cli") | not' "$WORK/shipyard-body"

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

# --- the scenarios input: rystic/scenarios/ and only it, once it holds one -----------
expect_fail scenarios-not-boolean 'scenarios must be true or false' "$L" "$STACK" INPUT_SCENARIOS=yes
expect_fail scenarios-with-stack-file 'scenarios runs rystic compose scenarios, which needs rystic compose' "$L" "$STACK" INPUT_SCENARIOS=true
expect_fail scenarios-with-compose-file 'scenarios runs rystic compose scenarios, which needs rystic compose' "$L" "$COMPOSE" INPUT_SCENARIOS=true
expect_fail scenarios-cli-0.0.63 'scenarios needs rystic-version 0.0.64 or newer' "$T" "$APP" INPUT_SCENARIOS=true INPUT_RYSTIC_VERSION=0.0.63
expect_ok scenarios-cli-0.0.64 "$T" "$APP" INPUT_SCENARIOS=true INPUT_RYSTIC_VERSION=0.0.64
expect_ok scenarios-cli-0.0.100 "$T" "$APP" INPUT_SCENARIOS=true INPUT_RYSTIC_VERSION=0.0.100
# A rystic that records each call, from where, and exits FAKE_SCENARIOS_EXIT.
mkdir -p "$WORK/scbin"
printf '%s\n' '#!/usr/bin/env bash' 'echo "$PWD: $*" >>"$FAKE_RYSTIC_OUT"' 'exit "${FAKE_SCENARIOS_EXIT:-0}"' >"$WORK/scbin/rystic"
chmod +x "$WORK/scbin/rystic"
SC_APP=$WORK/sc-app
mkdir -p "$SC_APP"
touch "$SC_APP/rystic.yaml"
# scenario_case NAME VAR=VALUE...: check with scenarios: true in $SC_APP, then
# test with the recording rystic; sets $out, $rc and $calls.
scenario_case() {
  local name=$1
  shift
  rm -f "$WORK/rystic-calls"
  STATE_OF='' run_case "$name-check" "$T" INPUT_WORKING_DIRECTORY="${SC_DIR:-$SC_APP}" INPUT_SCENARIOS=true "$@"
  [ "$rc" = 0 ] || { fail "$name: check exit $rc: $out"; return; }
  STATE_OF=$name-check SUB='test' run_case "$name" PATH="$WORK/scbin:$PATH" FAKE_RYSTIC_OUT="$WORK/rystic-calls" "$@"
  calls=$(cat "$WORK/rystic-calls" 2>/dev/null || true)
}
# Before any scenario is in rystic/scenarios/, only run runs and its exit is the step's.
scenario_case scenarios-none INPUT_RUN='echo app-tests-ran'
assert "scenarios-none: passes" [ "$rc" = 0 ]
assert "scenarios-none: ran run" grep -qx app-tests-ran <<<"$out"
assert "scenarios-none: ran no scenarios" [ -z "$calls" ]
assert "scenarios-none: says no scenario is there yet, and that only run ran" grep -qF 'rystic/scenarios/ holds no scenario yet, so only run ran. A scenario' <<<"$out"
scenario_case scenarios-none-run-fails INPUT_RUN='exit 4'
assert "scenarios-none-run-fails: exit status is run's" [ "$rc" = 4 ]
# A folder elsewhere under rystic/, such as a day's verification with a known-failing bug, never runs.
mkdir -p "$SC_APP/rystic/scenarios" "$SC_APP/rystic/verifications/2026-12-09/scenarios/signup" "$SC_APP/rystic/verifications/2026-12-09/bugs/refund"
touch "$SC_APP/rystic/scenarios/.gitkeep"
scenario_case scenarios-only-dotfiles INPUT_RUN='true'
assert "scenarios-only-dotfiles: passes" [ "$rc" = 0 ]
assert "scenarios-only-dotfiles: runs no scenarios while rystic/scenarios/ holds only a dotfile" [ -z "$calls" ]
# A promoted scenario runs: one call of rystic compose scenarios, beside rystic.yaml, with run's exit.
mkdir -p "$SC_APP/rystic/scenarios/signup"
scenario_case scenarios-promoted INPUT_RUN='echo app-tests-ran'
assert "scenarios-promoted: passes" [ "$rc" = 0 ]
assert "scenarios-promoted: ran run first" grep -qx app-tests-ran <<<"$out"
assert "scenarios-promoted: ran rystic compose scenarios once, beside rystic.yaml, with run's exit" [ "$calls" = "$SC_APP: compose scenarios --app-exit 0" ]
assert "scenarios-promoted: names no scenario, so the CLI runs rystic/scenarios/ alone" bash -c '! grep -q verifications <<<"$1"' _ "$calls"
scenario_case scenarios-fail INPUT_RUN='true' FAKE_SCENARIOS_EXIT=12
assert "scenarios-fail: exit status is the scenarios' when run passed" [ "$rc" = 12 ]
scenario_case scenarios-run-fails INPUT_RUN=$'echo first\nexit 3\necho never-printed' FAKE_SCENARIOS_EXIT=0
assert "scenarios-run-fails: exit status is run's" [ "$rc" = 3 ]
assert "scenarios-run-fails: a failing line still stops run" bash -c '! grep -q never-printed <<<"$1"' _ "$out"
assert "scenarios-run-fails: the scenarios still run, given run's exit" [ "$calls" = "$SC_APP: compose scenarios --app-exit 3" ]
# A run that calls the scenarios itself gets no second call.
for r in 'rystic compose scenarios' 'echo app && rystic compose --frozen scenarios checkout' $'set -e\nrystic  compose   scenarios'; do
  scenario_case "scenarios-run-calls-them $r" INPUT_RUN="$r"
  assert "scenarios-run-calls-them $r: one call, run's own" [ "$(grep -c . <<<"$calls")" = 1 ]
  assert "scenarios-run-calls-them $r: says the action runs none of its own" grep -qF 'run calls rystic compose scenarios itself' <<<"$out"
done
scenario_case scenarios-run-names-another INPUT_RUN='echo rystic compose scenarios-report'
assert "scenarios-run-names-another: a longer word is no call, so the action runs them" [ "$calls" = "$SC_APP: compose scenarios --app-exit 0" ]
# Without the input, the action never runs them, whatever rystic/scenarios/ holds.
STATE_OF='' run_case scenarios-off-check "$T" INPUT_WORKING_DIRECTORY="$SC_APP"
rm -f "$WORK/rystic-calls"
STATE_OF=scenarios-off-check SUB='test' run_case scenarios-off INPUT_RUN='true' PATH="$WORK/scbin:$PATH" FAKE_RYSTIC_OUT="$WORK/rystic-calls"
assert "scenarios-off: passes" [ "$rc" = 0 ]
assert "scenarios-off: runs no scenarios" [ ! -e "$WORK/rystic-calls" ]
assert "scenarios-off: says nothing of them" bash -c '! grep -q "rystic/scenarios" <<<"$1"' _ "$out"
# With an empty run, only the scenarios run, and with no app tests the CLI gets no --app-exit.
expect_fail run-empty-without-scenarios 'or set scenarios: true to run only your scenarios' "$T" INPUT_WORKING_DIRECTORY="$SC_APP" INPUT_RUN=
scenario_case scenarios-empty-run INPUT_RUN= FAKE_SCENARIOS_EXIT=12
assert "scenarios-empty-run: exit status is the scenarios'" [ "$rc" = 12 ]
assert "scenarios-empty-run: runs the scenarios with no app exit" [ "$calls" = "$SC_APP: compose scenarios" ]
mkdir -p "$WORK/sc-none"
touch "$WORK/sc-none/rystic.yaml"
SC_DIR=$WORK/sc-none scenario_case scenarios-empty-run-none INPUT_RUN=
assert "scenarios-empty-run-none: passes" [ "$rc" = 0 ]
assert "scenarios-empty-run-none: runs nothing" [ -z "$calls" ]
assert "scenarios-empty-run-none: says nothing ran" grep -qF 'holds no scenario yet, so nothing ran' <<<"$out"
# A rystic/scenarios that is no folder the action can read goes to the CLI, which says why it cannot run it.
mkdir -p "$WORK/sc-file/rystic" "$WORK/sc-locked/rystic/scenarios/signup"
touch "$WORK/sc-file/rystic.yaml" "$WORK/sc-file/rystic/scenarios" "$WORK/sc-locked/rystic.yaml"
SC_DIR=$WORK/sc-file scenario_case scenarios-a-file INPUT_RUN='true'
assert "scenarios-a-file: the CLI is asked" [ "$calls" = "$WORK/sc-file: compose scenarios --app-exit 0" ]
chmod 000 "$WORK/sc-locked/rystic/scenarios"
SC_DIR=$WORK/sc-locked scenario_case scenarios-unreadable INPUT_RUN='true'
chmod 755 "$WORK/sc-locked/rystic/scenarios"
if [ "$(id -u)" != 0 ]; then
  assert "scenarios-unreadable: the CLI is asked" [ "$calls" = "$WORK/sc-locked: compose scenarios --app-exit 0" ]
fi
chmod 000 "$WORK/sc-locked/rystic"
SC_DIR=$WORK/sc-locked scenario_case scenarios-rystic-unreadable INPUT_RUN='true'
chmod 755 "$WORK/sc-locked/rystic"
if [ "$(id -u)" != 0 ]; then
  assert "scenarios-rystic-unreadable: the CLI is asked" [ "$calls" = "$WORK/sc-locked: compose scenarios --app-exit 0" ]
fi
mkdir -p "$WORK/sc-rystic-file"
touch "$WORK/sc-rystic-file/rystic.yaml" "$WORK/sc-rystic-file/rystic"
SC_DIR=$WORK/sc-rystic-file scenario_case scenarios-rystic-a-file INPUT_RUN='true'
assert "scenarios-rystic-a-file: the CLI is asked" [ "$calls" = "$WORK/sc-rystic-file: compose scenarios --app-exit 0" ]
# Under runs: nightly, a promoted scenario runs on the nightly tick and nothing runs on any other trigger.
NIGHTLY_APP=$WORK/sc-nightly
runs_yaml "$NIGHTLY_APP" 'runs: nightly'
mkdir -p "$NIGHTLY_APP/rystic/scenarios/signup" "$NIGHTLY_APP/rystic/verifications/2026-12-09/bugs/refund"
expect_runs scenarios-nightly-tick "$NIGHTLY_APP" schedule 07 INPUT_SCENARIOS=true
rm -f "$WORK/rystic-calls"
STATE_OF=scenarios-nightly-tick SUB='test' run_case scenarios-nightly-tick-test PATH="$WORK/scbin:$PATH" FAKE_RYSTIC_OUT="$WORK/rystic-calls"
assert "scenarios-nightly-tick: the promoted scenario runs on the nightly tick" [ "$(cat "$WORK/rystic-calls" 2>/dev/null)" = "$NIGHTLY_APP: compose scenarios --app-exit 0" ]
expect_skips scenarios-nightly-other-tick "$NIGHTLY_APP" schedule 18 INPUT_SCENARIOS=true
expect_skips scenarios-nightly-pull-request "$NIGHTLY_APP" pull_request 07 INPUT_SCENARIOS=true
# With post-results, the scenarios' output joins the test log post sends.
scenario_case scenarios-posted INPUT_RUN='echo app-tests-ran' INPUT_POST_RESULTS=true
assert "scenarios-posted: passes" [ "$rc" = 0 ]
assert "scenarios-posted: the test log holds run's output" grep -qx app-tests-ran "$WORK/state-scenarios-posted-check/test.log"

# --- the disk clean-up ---------------------------------------------------------
expect_fail free-disk-not-boolean 'free-disk must be true or false' "$L" "$STACK" INPUT_FREE_DISK=yes

# disk_tree: a fake hosted image under $DISK: the Android SDK, .NET, Haskell,
# and a tool cache with CodeQL, Go and two Pythons.
DISK=$WORK/disk-root
CACHE=$DISK/opt/hostedtoolcache
disk_tree() {
  rm -rf "$DISK"
  local d
  for d in usr/local/lib/android/sdk/ndk/27 usr/local/lib/android/sdk/build-tools/35 usr/share/dotnet/sdk opt/ghc/9.8 \
    opt/hostedtoolcache/CodeQL/2.19/x64 opt/hostedtoolcache/go/1.22/x64 \
    opt/hostedtoolcache/Python/3.12.3/x64/bin opt/hostedtoolcache/Python/3.11.9/x64; do
    mkdir -p "$DISK/$d" && touch "$DISK/$d/file"
  done
  # What the image's own environment names, which keeps nothing.
  mkdir -p "$DISK/etc"
  printf '%s\n' "ANDROID_HOME=$DISK/usr/local/lib/android/sdk" "GOROOT_1_22_X64=$CACHE/go/1.22/x64" \
    "PATH=\"$DISK/usr/share/dotnet:/usr/bin\"" >"$DISK/etc/environment"
}
IMAGE_ENV=(ANDROID_HOME="$DISK/usr/local/lib/android/sdk" GOROOT_1_22_X64="$CACHE/go/1.22/x64")
HOSTED=(RUNNER_ENVIRONMENT=github-hosted RUNNER_OS=Linux ImageOS=ubuntu24 RYSTIC_FREE_DISK_ROOT="$DISK" RYSTIC_FREE_DISK_SUDO= AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache)
gone() { [ ! -e "$DISK/$1" ]; }
# disk_settled STATE: waits for the deletion the disk step in STATE left running.
disk_settled() {
  local f
  f=$(cat "$WORK/state-$1/vars/disk_done" 2>/dev/null) || return 0
  for _ in $(seq 30); do [ -f "$f" ] && return 0; sleep 1; done
}
kept() { [ -e "$DISK/$1" ]; }

expect_ok disk-check "$L" "$STACK"
disk_tree
STATE_OF=disk-check SUB=disk run_case disk-hosted "${HOSTED[@]}" "${IMAGE_ENV[@]}" PATH="$DISK/usr/share/dotnet:$PATH" pythonLocation="$CACHE/Python/3.12.3/x64"
assert "disk-hosted: exits 0" [ "$rc" = 0 ]
assert "disk-hosted: logs the free disk before" grep -qE '^rystic-action: free disk before: [0-9.]+ GB$' <<<"$out"
assert "disk-hosted: leaves the deletion in the background" grep -qF 'deleting in the background: up waits for it only while the free disk is under 10 GB' <<<"$out"
disk_settled disk-check
STATE_OF=disk-check SUB=logs run_case disk-hosted-logs "${HOSTED[@]}"
assert "disk-hosted: logs the free disk after, once the deletion ends" grep -qE '^rystic-action: free disk after: [0-9.]+ GB$' <<<"$out"
for d in usr/local/lib/android usr/share/dotnet opt/ghc opt/hostedtoolcache/CodeQL opt/hostedtoolcache/go opt/hostedtoolcache/Python/3.11.9; do
  assert "disk-hosted: deletes $d" gone "$d"
done
assert "disk-hosted: keeps the Python the environment names" kept opt/hostedtoolcache/Python/3.12.3/x64/bin/file

# A toolchain a setup action, the job or the test command names stays.
disk_tree
STATE_OF=disk-check SUB=disk run_case disk-setup-dotnet "${HOSTED[@]}" DOTNET_ROOT="$DISK/usr/share/dotnet/" \
  PATH="$DISK/usr/local/.ghcup/bin:$PATH" AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache/ GOROOT="$CACHE/go/1.22"
disk_settled disk-check
assert "disk-setup-dotnet: keeps the .NET DOTNET_ROOT names" kept usr/share/dotnet/sdk/file
assert "disk-setup-dotnet: keeps the Go a value ending at its version names, with a trailing slash on the tool cache" kept opt/hostedtoolcache/go/1.22/x64/file
assert "disk-setup-dotnet: still deletes the Android SDK" gone usr/local/lib/android
expect_ok disk-run-names "$L" "$STACK" INPUT_RUN="$CACHE/Python/3.11.9/x64/bin/python -m pytest"
disk_tree
STATE_OF=disk-run-names SUB=disk run_case disk-run-names-run "${HOSTED[@]}"
disk_settled disk-run-names
assert "disk-run-names: keeps the Python run names" kept opt/hostedtoolcache/Python/3.11.9/x64/file
assert "disk-run-names: deletes the other Python" gone opt/hostedtoolcache/Python/3.12.3

disk_tree
STATE_OF=disk-check SUB=disk run_case disk-custom-image "${HOSTED[@]}" ImageOS=
assert "disk-custom-image: deletes nothing" kept usr/local/lib/android/sdk/ndk/27/file
touch "$DISK/.dockerenv"
STATE_OF=disk-check SUB=disk run_case disk-container "${HOSTED[@]}"
assert "disk-container: says so" grep -qF 'not a GitHub-hosted Linux runner' <<<"$out"
assert "disk-container: deletes nothing" kept usr/local/lib/android/sdk/ndk/27/file
rm -f "$DISK/.dockerenv"

disk_tree
STATE_OF=disk-check SUB=disk run_case disk-self-hosted "${HOSTED[@]}" RUNNER_ENVIRONMENT=self-hosted
assert "disk-self-hosted: says so" grep -qF 'not a GitHub-hosted Linux runner' <<<"$out"
assert "disk-self-hosted: deletes nothing" kept usr/local/lib/android/sdk/ndk/27/file
STATE_OF=disk-check SUB=disk run_case disk-macos "${HOSTED[@]}" RUNNER_OS=macOS
assert "disk-macos: deletes nothing" kept usr/share/dotnet/sdk/file
STATE_OF=disk-check SUB=disk run_case disk-no-sudo "${HOSTED[@]}" RYSTIC_FREE_DISK_SUDO=false
assert "disk-no-sudo: says so" grep -qF 'no passwordless sudo' <<<"$out"
assert "disk-no-sudo: deletes nothing" kept opt/ghc/9.8/file

expect_ok disk-off "$L" "$STACK" INPUT_FREE_DISK=false
STATE_OF=disk-off SUB=disk run_case disk-off-run "${HOSTED[@]}"
assert "disk-off: says so" grep -qF 'free-disk is false' <<<"$out"
assert "disk-off: deletes nothing" kept opt/hostedtoolcache/CodeQL/2.19/x64/file

# A slow deletion: the step ends at its wait and leaves the rest running.
printf '#!/bin/sh\n[ "$1" = true ] || sleep 3\nexec "$@"\n' >"$WORK/slow-sudo" && chmod +x "$WORK/slow-sudo"
start=$SECONDS
STATE_OF=disk-check SUB=disk run_case disk-slow "${HOSTED[@]}" RYSTIC_FREE_DISK_SUDO="$WORK/slow-sudo"
assert "disk-slow: exits 0" [ "$rc" = 0 ]
assert "disk-slow: ends before the deletion does" [ $((SECONDS - start)) -lt 3 ]
assert "disk-slow: says up waits only while disk is short" grep -qF 'up waits for it only while the free disk is under' <<<"$out"
assert "disk-slow: leaves the wait to up" grep -qx pending "$WORK/state-disk-check/vars/disk"
slow_done=$(cat "$WORK/state-disk-check/vars/disk_done")
# A second use of the action in the job: the first deletion's end never marks it done.
expect_ok disk-check "$L" "$STACK"
disk_tree
STATE_OF=disk-check SUB=disk run_case disk-slow-again "${HOSTED[@]}" RYSTIC_FREE_DISK_SUDO="$WORK/slow-sudo"
assert "disk-slow-again: its own done file" [ "$(cat "$WORK/state-disk-check/vars/disk_done")" != "$slow_done" ]
for _ in $(seq 60); do [ -f "$(cat "$WORK/state-disk-check/vars/disk_done")" ] && break; sleep 1; done
assert "disk-slow: the deletion finishes in the background" gone usr/local/lib/android

# up builds at once with the floor free, and waits for the deletion under it.
mkdir -p "$WORK/fakeup"
printf '%s\n' '#!/usr/bin/env bash' 'echo "{\"data\":{\"project\":\"p\",\"instances\":[]}}"' >"$WORK/fakeup/rystic"
chmod +x "$WORK/fakeup/rystic"
# A df that says FAKE_DF_KB (default 9 GB) is free, so the floor cases hold on any machine.
printf '%s\n' '#!/bin/sh' 'echo "Filesystem 1024-blocks Used Available Capacity Mounted on"' 'echo "/dev/x 100000000 1 ${FAKE_DF_KB:-9437184} 91% /"' >"$WORK/fakeup/df"
chmod +x "$WORK/fakeup/df"
printf '#!/bin/sh\n[ "$1" = true ] || sleep 4\nexec "$@"\n' >"$WORK/slower-sudo" && chmod +x "$WORK/slower-sudo"
expect_ok disk-floor "$L" "$STACK"
disk_tree
STATE_OF=disk-floor SUB=disk run_case disk-floor-disk "${HOSTED[@]}" RYSTIC_FREE_DISK_SUDO="$WORK/slower-sudo"
start=$SECONDS
STATE_OF=disk-floor SUB=up run_case disk-floor-room "${HOSTED[@]}" "$L" PATH="$WORK/fakeup:$PATH" RYSTIC_FREE_DISK_FLOOR_GB=0
assert "disk-floor-room: passes" [ "$rc" = 0 ]
assert "disk-floor-room: builds without waiting" [ $((SECONDS - start)) -lt 3 ]
assert "disk-floor-room: says the clean-up goes on" grep -qF 'building while the disk clean-up finishes' <<<"$out"
assert "disk-floor-room: leaves the deletion pending" grep -qx pending "$WORK/state-disk-floor/vars/disk"
STATE_OF=disk-floor SUB=up run_case disk-floor-short "${HOSTED[@]}" "$L" PATH="$WORK/fakeup:$PATH" RYSTIC_FREE_DISK_FLOOR_GB=999999
assert "disk-floor-short: passes" [ "$rc" = 0 ]
assert "disk-floor-short: waits for the deletion" gone usr/local/lib/android
assert "disk-floor-short: logs the free disk after" grep -qE '^rystic-action: free disk after: [0-9.]+ GB$' <<<"$out"
assert "disk-floor-short: marks it finished" grep -qx finished "$WORK/state-disk-floor/vars/disk"
# A floor that is no small whole number is the default's.
for floor in 7.5 99999999999999; do
  disk_tree
  STATE_OF=disk-floor SUB=disk run_case "disk-floor-$floor-disk" "${HOSTED[@]}" RYSTIC_FREE_DISK_SUDO="$WORK/slower-sudo"
  STATE_OF=disk-floor SUB=up run_case "disk-floor-$floor" "${HOSTED[@]}" "$L" PATH="$WORK/fakeup:$PATH" RYSTIC_FREE_DISK_FLOOR_GB=$floor
  assert "disk-floor-$floor: passes" [ "$rc" = 0 ]
  assert "disk-floor-$floor: waits at the 10 GB floor, above the 9 GB free" grep -qE '^rystic-action: free disk after:' <<<"$out"
  assert "disk-floor-$floor: never builds early" bash -c '! grep -q "GB or more" <<<"$1"' _ "$out"
  disk_settled disk-floor
done
# Six digits at most: 000011 is 11 GB, 0000011 the default 10, with 12 GB free.
for pair in 000011:11 0000011:10; do
  disk_tree
  STATE_OF=disk-floor SUB=disk run_case "disk-floor-${pair%%:*}-disk" "${HOSTED[@]}" RYSTIC_FREE_DISK_SUDO="$WORK/slower-sudo"
  STATE_OF=disk-floor SUB=up run_case "disk-floor-${pair%%:*}" "${HOSTED[@]}" "$L" PATH="$WORK/fakeup:$PATH" FAKE_DF_KB=12582912 RYSTIC_FREE_DISK_FLOOR_GB=${pair%%:*}
  assert "disk-floor-${pair%%:*}: builds at a ${pair#*:} GB floor" grep -qF ", ${pair#*:} GB or more: building" <<<"$out"
  disk_settled disk-floor
done
# A leading zero reads as base 10.
disk_tree
STATE_OF=disk-floor SUB=disk run_case disk-floor-08-disk "${HOSTED[@]}" RYSTIC_FREE_DISK_SUDO="$WORK/slower-sudo"
STATE_OF=disk-floor SUB=up run_case disk-floor-08 "${HOSTED[@]}" "$L" PATH="$WORK/fakeup:$PATH" RYSTIC_FREE_DISK_FLOOR_GB=08
assert "disk-floor-08: passes" [ "$rc" = 0 ]
assert "disk-floor-08: builds at an 8 GB floor, under the 9 GB free" grep -qF ', 8 GB or more: building' <<<"$out"
disk_settled disk-floor

echo
if [ "$failures" -gt 0 ]; then
  echo "$failures failed"
  exit 1
fi
echo "all passed"
