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
for v in 0.0.0-dev.202611222142.g24d20b7446ab 0.0.0-dev latest-dev; do
  expect_fail "rystic-version-dev-refused $v" 'rystic-version must be a version such as 0.0.41, or latest; not ' "$L" "$STACK" INPUT_RYSTIC_VERSION="$v"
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
assert "rystic-compose-logs: no verify folder without one" [ ! -e "$WORK/state-rystic-compose-up-state/logs/verify" ]
# rystic verify's verdict.json and worker logs ride in the logs folder.
VL=$WORK/app/.rystic/verify
mkdir -p "$VL/workers/checkout flow"
echo '{"pass":true}' >"$VL/verdict.json"
echo "worker line" >"$VL/workers/checkout flow/k6.log"
rm -f "$WORK/rc/"*
SUB='logs' STATE_OF=rystic-compose-up-state run_case rystic-compose-verify-logs "$FC" "$RC_OUT"
OUTL=$WORK/state-rystic-compose-up-state/logs/verify
assert "rystic-compose-verify-logs: passes" [ "$rc" = 0 ]
assert "rystic-compose-verify-logs: copies verdict.json" grep -qx '{"pass":true}' "$OUTL/verdict.json"
assert "rystic-compose-verify-logs: copies nested worker logs" grep -qx 'worker line' "$OUTL/workers/checkout flow/k6.log"
assert "rystic-compose-verify-logs: keeps compose.log" grep -qF 'a service log line' "$WORK/state-rystic-compose-up-state/logs/compose.log"
# A pre-existing folder whose verdict.json was rewritten during this run still rides in the logs folder.
rm -rf "$OUTL"
touch -t 200001010000 "$VL"
touch -t 203001010000 "$VL/verdict.json"
SUB='logs' STATE_OF=rystic-compose-up-state run_case rystic-compose-verify-logs-updated "$FC" "$RC_OUT"
assert "rystic-compose-verify-logs-updated: copies updated verdict" grep -qx '{"pass":true}' "$OUTL/verdict.json"
# A folder and verdict older than this run's up are a kept workspace's leftover, and stay out.
rm -rf "$OUTL"
touch -t 200001010000 "$VL" "$VL/verdict.json" && SUB='logs' STATE_OF=rystic-compose-up-state run_case rystic-compose-verify-logs-stale "$FC" "$RC_OUT"
assert "rystic-compose-verify-logs-stale: leaves it out" [ ! -e "$OUTL" ]
rm -rf "$VL"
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
trap 'rm -rf "$WORK"; kill ${SERVER_PID:-} ${EXCHANGE_PID:-} 2>/dev/null' EXIT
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

# The exchange runs where a stack-file needs no Docker login too, so up still gets a key.
mkdir -p "$WORK/nodocker"
for tool in bash env cat sed tr base64 mkdir rm dirname basename jq curl awk grep head ls sleep date od chmod; do ln -sf "$(command -v "$tool")" "$WORK/nodocker/$tool"; done
printf '%s\n' "200 - {\"token\":\"$EX_KEY\"}" >"$WORK/exchange-script"
printf 0 >"$WORK/exchange-oidc-empty"
run_case exchange-nodocker-check "$STACK" "${EX_OIDC[@]}"
STATE_OF=exchange-nodocker-check SUB='login' run_case exchange-nodocker "${EX_OIDC[@]}" PATH="$WORK/nodocker"
assert "exchange-nodocker: passes" [ "$rc" = 0 ]
assert "exchange-nodocker: saves the key" [ "$(cat "$WORK/state-exchange-nodocker-check/vars/exchanged_key")" = "$EX_KEY" ]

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
