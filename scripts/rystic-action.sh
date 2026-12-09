#!/usr/bin/env bash
# The steps of the Rystic action, one subcommand per step of action.yml:
#
#   check     ends the run, passing, with skip=true when rystic.yaml's runs
#             key leaves out its trigger; else validates the inputs and the
#             credential's shape, masks the credential, and saves the other
#             inputs for the later steps
#   runs      check/action.yml's step: skip=true or skip=false as check
#             decides, and nothing else, for the steps before the action
#   started   with post-results, tells the Shipyard GitHub App the run has
#             started, so its check shows in progress until post sends the
#             results; a failure is a notice, never a failed run
#   disk      on a GitHub-hosted Linux runner, with free-disk, deletes what the
#             image preinstalls that no stack uses, in the background; up
#             waits for it only while the free disk is under the floor
#   install   installs the rystic CLI at rystic-version and puts it on PATH,
#             timing itself; a prerelease build comes from BUILDS_URL over the
#             job's OIDC token
#   login     with no credential set, trades the job's OIDC token for a key;
#             then logs Docker in to registry.rystic.ai with the credential
#   up        starts the stack: the stack-file's simulators (rystic up), the
#             compose-file's services (docker compose up --wait), or with
#             neither, the app's Compose files beside the simulators the
#             working directory's rystic.yaml pins (rystic compose --frozen up;
#             with a prerelease build, its simulator images first; on a
#             GitHub-hosted runner, with the build cache's token the cache
#             step saved)
#   baseline  on a pull request with rystic compose, writes .rystic/baseline.json:
#             the base commit's earlier scenario results, or why there are none
#   start     starts the start command in the background, then waits
#   wait      waits for the wait-for URL to answer
#   test      runs the run command, then with scenarios each scenario in
#             rystic/scenarios/ beside rystic.yaml, if it holds any; exits
#             with run's status, or the scenarios' when run passed
#   logs      writes the simulators', gateway's, Compose services' and app's logs
#   down      stops the app and tears the stack down
#   report    writes results.json, the step outputs and the job summary from
#             the steps' outcomes and the results rystic compose wrote
#   save      on a push, or a pull request from the repository itself, names
#             the artifact that keeps this run's scenario results as a baseline
#   post      with post-results, sends them, the end of the test's output and
#             the run's length to the Shipyard GitHub App over the job's OIDC
#             token; a failure is a warning, never a failed run
#   cache     on a GitHub-hosted runner, saves the build cache up only read,
#             with the token the second cache step saved; a failure is a
#             warning, never a failed run
#
# check reads the inputs from INPUT_<NAME> variables (dashes as underscores);
# the later steps read what check saved. The credential is the license or the
# API key: the license or token input, else RYSTIC_LICENSE or RYSTIC_TOKEN,
# else a key the exchange gives. Only login and up use it; post gets it only
# to leave it out of what it sends.
# The steps share $RYSTIC_ACTION_STATE (default $RUNNER_TEMP/rystic-action).
set -euo pipefail

STATE=${RYSTIC_ACTION_STATE:-${RUNNER_TEMP:?RUNNER_TEMP is not set}/rystic-action}
LOGS=$STATE/logs
BIN=$STATE/bin
export RYSTIC_HOME=${RYSTIC_HOME:-$STATE/home}
RUNNER_DOCKER_CONFIG=${DOCKER_CONFIG:-}
export DOCKER_CONFIG=$STATE/docker-config
export PATH=$BIN:$PATH
REGISTRY=registry.rystic.ai
INSTALL_URL=https://www.rystic.ai/install.sh
# Where post sends the results, where started says the run began (the same
# App), and the audience of the token both send.
RESULTS_URL=${RYSTIC_RESULTS_URL:-https://app.rystic.ai/v1/results}
STARTED_URL=''
if [[ $RESULTS_URL =~ ^[A-Za-z][A-Za-z0-9+.-]*://[^/]+ ]]; then STARTED_URL=${BASH_REMATCH[0]}/v1/runs/started; fi
RESULTS_AUDIENCE=https://app.rystic.ai
# Where login trades the job's OIDC token for a key, and its token's audience,
# which the results URL refuses; the most it waits on a Retry-After.
EXCHANGE_URL=${RYSTIC_EXCHANGE_URL:-https://www.rystic.ai/api/github/exchange}
EXCHANGE_AUDIENCE=https://www.rystic.ai
EXCHANGE_MAX_WAIT=30
# A prerelease build's version, and where its files come from with a token for
# RESULTS_AUDIENCE: the CLI, each simulator's image and the manifest of both.
PRERELEASE='^0\.0\.0-dev\.[0-9]{12}\.g[0-9a-f]{12}$'
BUILDS_URL=${RYSTIC_BUILDS_URL:-https://app.rystic.ai/v1/dev-builds}
# The most of the test's output post sends, and the most it sends at all,
# under the App's 1 MiB; past that it leaves results.json out.
POST_LOG_BYTES=65536
POST_MAX_BYTES=1000000
# wait-timeout's default, as action.yml and the README state it.
WAIT_TIMEOUT_DEFAULT=300
SAVED_INPUTS='RYSTIC_VERSION START WAIT_FOR WAIT_TIMEOUT RUN STRICT LOGS_NAME POST_RESULTS FREE_DISK SCENARIOS'
# What GitHub's hosted Linux image preinstalls that no stack uses: the Android
# SDK, .NET and Haskell. disk deletes these and the hosted tool cache, but for
# the toolchains a setup action put on PATH or in the environment.
FREE_DISK_DIRS='/usr/local/lib/android /usr/share/dotnet /opt/ghc /usr/local/.ghcup'
# The most up waits for the deletion, and the free disk, in GB, at which it
# builds without waiting: an image build fills the disk over minutes, and the
# deletion ends in about one.
FREE_DISK_UP_WAIT=600
FREE_DISK_FLOOR_GB=${RYSTIC_FREE_DISK_FLOOR_GB:-10}
if [[ $FREE_DISK_FLOOR_GB =~ ^[0-9]{1,6}$ ]]; then FREE_DISK_FLOOR_GB=$((10#$FREE_DISK_FLOOR_GB)); else FREE_DISK_FLOOR_GB=10; fi
# What the cache step saves of the job's environment for up: the token and
# URLs of GitHub's cache service, which the app's image build reads.
BUILD_CACHE_VARS="ACTIONS_RUNTIME_TOKEN ACTIONS_RESULTS_URL ACTIONS_CACHE_URL ACTIONS_CACHE_SERVICE_V2"
# The first CLI with rystic compose.
COMPOSE_CLI_VERSION=0.0.45
# The first CLI whose rystic compose scenarios takes --app-exit, and a run
# command that calls it: rystic compose, any flags, then scenarios.
SCENARIOS_CLI_VERSION=0.0.64
SCENARIOS_CALL='(^|[^A-Za-z0-9_-])rystic[[:space:]]+compose([[:space:]]+-[^[:space:]]*)*[[:space:]]+scenarios([^A-Za-z0-9_-]|$)'

die() {
  echo "::error title=rystic-action::$*"
  exit 1
}
note() { echo "rystic-action: $*"; }

# state_get KEY: what an earlier step saved under KEY, or empty.
state_get() { cat "$STATE/vars/$1" 2>/dev/null || true; }
state_set() { mkdir -p "$STATE/vars" && printf '%s' "$2" >"$STATE/vars/$1"; }

# input NAME: the input check saved, else INPUT_<NAME>.
input() {
  if [ -f "$STATE/vars/INPUT_$1" ]; then state_get "INPUT_$1"; else eval "printf '%s' \"\${INPUT_$1:-}\""; fi
}

# runner_docker ARGS...: docker with the runner's own config, before the
# private one replaced it.
runner_docker() {
  if [ -n "$RUNNER_DOCKER_CONFIG" ]; then DOCKER_CONFIG=$RUNNER_DOCKER_CONFIG docker "$@"; else env -u DOCKER_CONFIG docker "$@"; fi
}

# docker_host: the private config holds none of the runner's Docker contexts,
# so the steps after login reach the daemon login found. (A DOCKER_HOST the
# runner sets wins.)
docker_host() {
  local host
  host=$(state_get docker_host)
  if [ -z "${DOCKER_HOST:-}" ] && [ -n "$host" ]; then export DOCKER_HOST=$host; fi
}

workdir() {
  local dir
  dir=$(state_get workdir)
  dir=${dir:-${INPUT_WORKING_DIRECTORY:-.}}
  cd "$dir" 2>/dev/null || die "working-directory $dir: no such directory"
}

# license_json RAW: the license as one line of JSON, or fails. A license is the
# license file's JSON, or its base64.
license_json() {
  local raw=$1 decoded
  if [[ $raw =~ ^[[:space:]]*\{ ]]; then
    decoded=$raw
  else
    decoded=$(printf '%s' "$raw" | tr -d '[:space:]' | base64 -d 2>/dev/null) || return 1
  fi
  # jq's own messages stay out of the log: a parse error can quote the input.
  jq -ce -s 'if length == 1 and (.[0].payload | type == "string") and (.[0].signature | type == "string")
             then .[0] else error("not a license") end' <<<"$decoded" 2>/dev/null
}

# from_env: neither input is set, so RYSTIC_LICENSE and RYSTIC_TOKEN stand in.
from_env() { [[ ${INPUT_LICENSE:-} != *[![:space:]]* && ${INPUT_TOKEN:-} != *[![:space:]]* ]]; }

# license_raw, token: the license, and the API key without whitespace, from
# the inputs or else the environment.
license_raw() { if from_env; then printf '%s' "${RYSTIC_LICENSE:-}"; else printf '%s' "${INPUT_LICENSE:-}"; fi; }
token() { if from_env; then printf '%s' "${RYSTIC_TOKEN:-}"; else printf '%s' "${INPUT_TOKEN:-}"; fi | tr -d '[:space:]'; }

# credential_user: the registry user, token for an API key however it came.
credential_user() {
  case $(state_get credential) in token | exchange) echo token ;; *) echo license ;; esac
}

# credential_secret: what the registry and the stack get, the API key or the
# license as one line of JSON.
credential_secret() {
  case $(state_get credential) in
    token) token ;;
    exchange) state_get exchanged_key ;;
    *) license_json "$(license_raw)" ;;
  esac
}

# has_oidc: GitHub gives this job OIDC tokens (id-token: write, not a fork).
has_oidc() { [ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] && [ -n "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; }

# oidc_token AUDIENCE: the job's GitHub OIDC token for AUDIENCE, or nothing.
# The request token goes to curl on stdin, never in its arguments.
oidc_token() {
  printf 'header = "Authorization: bearer %s"\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN" |
    curl -fsS --max-time 30 --retry 2 --config - --get --data-urlencode "audience=$1" "$ACTIONS_ID_TOKEN_REQUEST_URL" |
    jq -r '.value // empty' 2>/dev/null
}

# one_line TEXT: TEXT on one line of at most 500 characters, for a log command.
one_line() { printf '%s' "$1" | tr '\r\n' '  ' | head -c 500; }

cmd_check() {
  rm -f "$STATE/vars/workdir"
  workdir
  ! skip_run || return 0
  local lic tok credential=license tname='the token input' lname='the license input'
  lic=$(license_raw) tok=$(token)
  if from_env; then tname=RYSTIC_TOKEN lname=RYSTIC_LICENSE; fi
  if [[ $lic != *[![:space:]]* && -z $tok ]]; then
    has_oidc || die "neither license nor token is set, and GitHub gives this job no OIDC token to trade for a key. To fix it, either install the Shipyard GitHub App on the repository, link it at https://www.rystic.ai/github/connect and grant the job permissions: id-token: write; or add your Rystic API key as the repository secret RYSTIC_TOKEN: create a Team (for CI) key at https://www.rystic.ai/account/api-keys, run gh secret set RYSTIC_TOKEN and paste it, and pass it as token: \${{ secrets.RYSTIC_TOKEN }} (or pass a license file as license: \${{ secrets.RYSTIC_LICENSE }}). Pull requests from forks get neither secrets nor an OIDC token, so skip this step for them (the README shows how)."
    credential=exchange
  fi
  if [[ $lic == *[![:space:]]* && -n $tok ]]; then die "set license or token, not both"; fi
  local tool
  for tool in jq curl; do command -v "$tool" >/dev/null || die "$tool is not installed on this runner, and the action needs it"; done
  if [ -n "$tok" ]; then
    if ! [[ $tok =~ ^rys_[A-Za-z0-9_-]{43}$ ]]; then
      if license_json "$tok" >/dev/null; then die "$tname holds a license file: pass it as license."; fi
      die "$tname is not a Rystic API key (rys_ and 43 more characters)."
    fi
    echo "::add-mask::$tok"
    credential=token
  fi
  [ "$credential" != license ] || cmd_check_license "$lic" "$lname"

  cmd_check_inputs "$credential"
}

# runs_setting: the top-level runs key of the stack-file, else of the
# working directory's rystic.yaml (none with a compose-file), as =VALUE,
# unquoted and without its comment; nothing when it is missing or null, and
# !next when its value starts on the next line, a list item's too.
runs_setting() {
  local file=${INPUT_STACK_FILE:-rystic.yaml}
  [ -n "${INPUT_STACK_FILE:-}" ] || [ -z "${INPUT_COMPOSE_FILE:-}" ] || return 0
  [ -f "$file" ] || return 0
  awk -v q="'" -v bom="$(printf '\357\273\277')" '
    NR == 1 && index($0, bom) == 1 { $0 = substr($0, length(bom) + 1) }
    { sub(/\r$/, "") }
    pending { if ($0 ~ /^[[:space:]]*(#|$)/) next; print ($0 ~ /^([[:space:]]|-[[:space:]]|-$)/ ? "!next" : ""); exit }
    $0 ~ "^(runs|\"runs\"|" q "runs" q ")[[:space:]]*:" {
      v = $0; sub(/^[^:]*:[[:space:]]*/, "", v); sub(/[[:space:]]+#.*$/, "", v); sub(/^#.*$/, "", v); sub(/[[:space:]]+$/, "", v)
      if (v == "") { pending = 1; next }
      if (v ~ /^(null|Null|NULL|~)$/) exit
      if (v ~ /^".*"$/ || (substr(v, 1, 1) == q && substr(v, length(v)) == q && length(v) > 1)) v = substr(v, 2, length(v) - 2)
      print "=" v; exit
    }' "$file"
}

# tick_hour: the UTC hour of the schedule tick this run is for: the latest
# time at or before now that the event's cron names, so a late start keeps
# its tick's hour; the hour now when the cron is not one minute and hours.
# Now is the time the job's first decision read, kept in the state for this
# run attempt alone, so the check sub-action and the action's check decide alike.
tick_hour() {
  local now run="${GITHUB_RUN_ID:-}.${GITHUB_RUN_ATTEMPT:-}" cron m h rest item lo hi step x t best=-1 last=-1 hours=()
  now=$(state_get tick_time)
  if [[ $now == "$run "* && ${now#* } =~ ^[0-9]{1,2}:[0-9]{2}$ ]]; then now=${now#* }; else
    now=${RYSTIC_ACTION_UTC_TIME:-$(date -u +%H:%M)}
    state_set tick_time "$run $now" || true
  fi
  t=$((10#${now%%:*} * 60 + 10#${now#*:}))
  cron=$(jq -r '.schedule // empty' "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null) || cron=''
  read -r m h rest <<<"$cron"
  if [[ ${m:-} =~ ^[0-9]{1,2}$ ]] && [ -n "${h:-}" ]; then
    for item in ${h//,/ }; do
      step=1
      [[ $item != */* ]] || { step=${item#*/}; item=${item%/*}; }
      case $item in
        '*') lo=0 hi=23 ;;
        *-*) lo=${item%-*} hi=${item#*-} ;;
        *) lo=$item hi=$item; [ "$step" = 1 ] || hi=23 ;;
      esac
      [[ $lo =~ ^[0-9]+$ && $hi =~ ^[0-9]+$ && $step =~ ^[1-9][0-9]*$ ]] || { hours=(); break; }
      for ((x = 10#$lo; x <= 10#$hi && x < 24; x += 10#$step)); do hours+=("$x"); done
    done
  fi
  [ "${#hours[@]}" -gt 0 ] || { echo $((t / 60)); return; }
  for x in "${hours[@]}"; do
    [ $((x * 60 + 10#$m)) -gt "$t" ] || [ "$x" -le "$best" ] || best=$x
    [ "$x" -le "$last" ] || last=$x
  done
  if [ "$best" -ge 0 ]; then echo "$best"; else echo "$last"; fi
}

# skip_run [quiet]: the run's trigger is not one rystic.yaml's runs key
# chooses, so the run ends here, passing, with skip=true and a note (quiet:
# no notice or summary), before it asks for a credential. every_pr (also no
# key) runs pull requests and pushes, every_6_hours each schedule tick,
# nightly the tick set from 06:00 to 11:59 UTC; any other trigger, such as
# workflow_dispatch, always runs.
skip_run() {
  local set runs='' event=${GITHUB_EVENT_NAME:-} hour why=''
  set=$(runs_setting)
  [ "$set" != '!next' ] || die "rystic.yaml: write runs: and its value on one line, such as runs: nightly"
  if [[ $set == =* ]]; then runs=${set#=}; else runs=every_pr; fi
  case $runs in
    every_pr | every_6_hours | nightly) ;;
    *) die "runs: $runs is not one of every_pr, every_6_hours or nightly, in rystic.yaml" ;;
  esac
  case $event in
    pull_request | pull_request_target | push) [ "$runs" = every_pr ] || why="it runs on a schedule, not on $event" ;;
    schedule)
      hour=$(tick_hour)
      if [ "$runs" = every_pr ]; then
        why='it runs on pull requests and pushes, not on a schedule'
      elif [ "$runs" = nightly ] && { [ "$hour" -lt 6 ] || [ "$hour" -ge 12 ]; }; then
        why="it runs once a day, on the tick set from 06:00 to 11:59 UTC, not the $(printf '%02d' "$hour"):xx tick"
      fi
      ;;
  esac
  [ -n "$why" ] || return 1
  note "skipped: rystic.yaml sets runs: $runs, so $why"
  [ -z "${GITHUB_OUTPUT:-}" ] || echo 'skip=true' >>"$GITHUB_OUTPUT"
  [ "${1:-}" != quiet ] || return 0
  echo "::notice title=rystic-action::Skipped: rystic.yaml sets runs: $runs, so $why. Edit runs in rystic.yaml to change when Rystic runs."
  [ -z "${GITHUB_STEP_SUMMARY:-}" ] ||
    printf '**Rystic skipped this run:** %s sets %s, so %s.\n' "\`rystic.yaml\`" "\`runs: $runs\`" "$why" >>"$GITHUB_STEP_SUMMARY" || true
}

# cmd_runs: skip_run's decision alone, in the working-directory input, for
# the steps a workflow puts before the action; of the state, it reads and
# saves only tick_hour's time.
cmd_runs() {
  cd "${INPUT_WORKING_DIRECTORY:-.}" 2>/dev/null || die "working-directory ${INPUT_WORKING_DIRECTORY:-.}: no such directory"
  skip_run quiet || { [ -z "${GITHUB_OUTPUT:-}" ] || echo 'skip=false' >>"$GITHUB_OUTPUT"; }
}

cmd_check_license() {
  local lic=$1 compact
  [[ $lic != rys_* ]] || die "$2 holds an API key (rys_...): pass it as token."
  compact=$(license_json "$lic") || die "$2 is not a Rystic license: pass the license file's JSON, or its base64."
  # Masked whole, by the fields a tool might print alone, and by each line of
  # wrapped base64. A mask under 8 characters would hide that text log-wide.
  local line raw_lines=
  [[ $lic =~ ^[[:space:]]*\{ ]] || raw_lines=$lic
  while IFS= read -r line; do
    line=$(printf '%s' "$line" | tr -d '[:space:]')
    [ "${#line}" -lt 8 ] || echo "::add-mask::$line"
  done < <(printf '%s\n' "$compact" "$raw_lines"; jq -r '.payload, .signature' <<<"$compact")
}

cmd_check_inputs() {
  local stack=${INPUT_STACK_FILE:-} compose=${INPUT_COMPOSE_FILE:-} mode file
  if [ -n "$stack" ] && [ -n "$compose" ]; then die "set stack-file or compose-file, not both"; fi
  if [ -n "$stack" ]; then
    mode=stack file=$stack
  elif [ -n "$compose" ]; then
    mode=compose file=$compose
  elif [ -f rystic.yaml ]; then
    mode=rystic-compose file=rystic.yaml
  else
    die "no rystic.yaml in $(pwd): run rystic compose up on your machine and commit the rystic.yaml it writes, or set stack-file or compose-file"
  fi
  [ -f "$file" ] || die "$mode-file $file: no such file under $(pwd)"
  # The variable itself, not RYSTIC_TOKEN_FILE or a comment; one process, as
  # an early exit in a pipe would read as a miss under pipefail.
  if [ "$1" != license ] && [ "$mode" = compose ] &&
    ! awk '!/^[[:space:]]*#/ && /(^|[^A-Za-z0-9_])RYSTIC_TOKEN([^A-Za-z0-9_]|$)/ { found = 1 } END { exit !found }' "$file"; then
    echo "::warning title=rystic-action::compose-file $file never names RYSTIC_TOKEN, so its simulators get no API key unless an env_file gives it: add RYSTIC_TOKEN: \${RYSTIC_TOKEN} to each simulator's environment"
  fi

  [ -n "${INPUT_RUN:-}" ] || [ "${INPUT_SCENARIOS:-}" = true ] ||
    die "the run input is empty: give the command that runs your tests, or set scenarios: true to run only your scenarios"
  case ${INPUT_STRICT:=false} in
    true | false) ;;
    *) die "strict must be true or false, not $INPUT_STRICT" ;;
  esac
  if [ "$INPUT_STRICT" = true ] && [ "$mode" = compose ]; then
    die "strict applies to a stack-file. In a Compose file, the rystic-gateway service's command holds the policy (rystic export compose writes it from the stack file's gateway: {strict: true})."
  fi
  if [ "$INPUT_STRICT" = true ] && [ "$mode" = rystic-compose ]; then
    die "strict applies to a stack-file. With rystic compose, rystic.yaml holds the policy: set gateway: {strict: true} there."
  fi
  case ${INPUT_FREE_DISK:=true} in
    true | false) ;;
    *) die "free-disk must be true or false, not $INPUT_FREE_DISK" ;;
  esac
  case ${INPUT_POST_RESULTS:=false} in
    true | false) ;;
    *) die "post-results must be true or false, not $INPUT_POST_RESULTS" ;;
  esac
  case ${INPUT_SCENARIOS:=false} in
    true | false) ;;
    *) die "scenarios must be true or false, not $INPUT_SCENARIOS" ;;
  esac
  if [ "$INPUT_SCENARIOS" = true ] && [ "$mode" != rystic-compose ]; then
    die "scenarios runs rystic compose scenarios, which needs rystic compose: set neither stack-file nor compose-file, and keep rystic.yaml in working-directory"
  fi
  case ${INPUT_WAIT_FOR:-} in
    '' | http://* | https://*) ;;
    *) die "wait-for must be an http:// or https:// URL, not $INPUT_WAIT_FOR" ;;
  esac
  [[ ${INPUT_WAIT_TIMEOUT:=$WAIT_TIMEOUT_DEFAULT} =~ ^[1-9][0-9]*$ ]] || die "wait-timeout must be a whole number of seconds, not $INPUT_WAIT_TIMEOUT"
  [[ ${INPUT_RYSTIC_VERSION:=latest} =~ ^(latest|[0-9]+\.[0-9]+\.[0-9]+)$ || $INPUT_RYSTIC_VERSION =~ $PRERELEASE ]] ||
    die "rystic-version must be a version such as 0.0.41, or latest; not $INPUT_RYSTIC_VERSION"
  if [ "$mode" = rystic-compose ] && [[ $INPUT_RYSTIC_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && version_before "$INPUT_RYSTIC_VERSION" "$COMPOSE_CLI_VERSION"; then
    die "rystic compose needs rystic-version $COMPOSE_CLI_VERSION or newer, not $INPUT_RYSTIC_VERSION. With neither stack-file nor compose-file set, the action runs rystic compose with rystic.yaml."
  fi
  if [ "$INPUT_SCENARIOS" = true ] && [[ $INPUT_RYSTIC_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && version_before "$INPUT_RYSTIC_VERSION" "$SCENARIOS_CLI_VERSION"; then
    die "scenarios needs rystic-version $SCENARIOS_CLI_VERSION or newer, not $INPUT_RYSTIC_VERSION"
  fi
  if [[ $INPUT_RYSTIC_VERSION =~ $PRERELEASE ]] && [ "$mode" != rystic-compose ]; then
    echo "::notice title=rystic-action::with a $mode-file, the simulators run their released images, not rystic $INPUT_RYSTIC_VERSION's"
  fi
  local refused='[":<>|*?\\/]'
  if [[ ${INPUT_LOGS_NAME:-} == *$refused* || ${INPUT_LOGS_NAME:-} == *[$'\r\n']* ]]; then
    die "logs-name may not hold \" : < > | * ? \\ / or a line break, which upload-artifact refuses: $INPUT_LOGS_NAME"
  fi

  local tick
  tick=$(state_get tick_time)
  rm -rf "$STATE"
  mkdir -p "$STATE" "$LOGS"
  [ -z "$tick" ] || state_set tick_time "$tick"
  local name
  for name in $SAVED_INPUTS; do state_set "INPUT_$name" "$(eval "printf '%s' \"\${INPUT_$name:-}\"")"; done
  state_set workdir "$(pwd)"
  state_set started "$(date +%s)"
  state_set mode "$mode"
  state_set credential "$1"
  state_set file "$(cd "$(dirname "$file")" && pwd)/$(basename "$file")"
  [ "$mode" = stack ] || state_set project "$(compose_project)"
  if [ "$mode" = rystic-compose ]; then note "inputs ok: rystic compose with $file"; else note "inputs ok: $mode-file $file"; fi
}

# version_before A B: version A (x.y.z) is older than version B.
version_before() {
  local IFS=. a b i
  read -r -a a <<<"$1"
  read -r -a b <<<"$2"
  for i in 0 1 2; do
    if [ "$((10#${a[i]}))" != "$((10#${b[i]}))" ]; then
      [ "$((10#${a[i]}))" -lt "$((10#${b[i]}))" ]
      return
    fi
  done
  return 1
}

# compose_project: COMPOSE_PROJECT_NAME, else one name per run, job and attempt.
compose_project() {
  if [ -n "${COMPOSE_PROJECT_NAME:-}" ]; then
    printf '%s' "$COMPOSE_PROJECT_NAME"
    return
  fi
  printf '%s' "rystic-${GITHUB_RUN_ID:-local}-${GITHUB_JOB:-job}-${GITHUB_RUN_ATTEMPT:-1}" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_-' '-'
}

# disk_free: the free space on the runner's root disk, in GB.
disk_free() { df -Pk "${RYSTIC_FREE_DISK_ROOT:-/}" | awk 'NR == 2 { printf "%.1f GB", $4 / 1048576 }'; }
# disk_free_kb: the same, in KB.
disk_free_kb() { df -Pk "${RYSTIC_FREE_DISK_ROOT:-/}" | awk 'NR == 2 { print $4 }'; }

# disk_named: one path a line, each a value or PATH entry of the environment
# that the image's own /etc/environment does not set in that variable, or a
# word of start or run: what a setup action or the job put there.
disk_named() {
  local root=${RYSTIC_FREE_DISK_ROOT:-}
  { env; printf '%s\n%s\n' "$(input START)" "$(input RUN)" | tr '[:blank:]' '\n'; } |
    awk -v base="$root/etc/environment" '
      # The image names a path by a variable, so NAME=path is the key: the
      # same path in another variable, such as DOTNET_ROOT, is the job'"'"'s.
      function each(line, f, parts, n, i, name) {
        name = ""
        if (match(line, /^[A-Za-z_][A-Za-z0-9_]*=/)) { name = substr(line, 1, RLENGTH); line = substr(line, RLENGTH + 1) }
        gsub(/"/, "", line)
        n = split(line, parts, ":")
        for (i = 1; i <= n; i++) {
          sub(/\/+$/, "", parts[i])
          if (parts[i] == "") continue
          if (f) image[name parts[i]] = 1
          else if (!((name parts[i]) in image)) print parts[i]
        }
      }
      BEGIN { while ((getline line < base) > 0) each(line, 1) }
      { each($0, 0) }'
}

# disk_kept PATH: a path disk_named names lies at or under PATH.
disk_kept() { awk -v p="$1" '$0 == p || index($0, p "/") == 1 { f = 1 } END { exit !f }' "$STATE/disk-named"; }

# disk_targets: what disk deletes, one path a line: the fixed directories and
# the hosted tool cache's toolchains, but for each one the job names.
disk_targets() {
  local root=${RYSTIC_FREE_DISK_ROOT:-} dir ver cache
  disk_named >"$STATE/disk-named"
  for dir in $FREE_DISK_DIRS; do
    [ -e "$root$dir" ] && ! disk_kept "$root$dir" && printf '%s\n' "$root$dir"
  done
  cache=$root${AGENT_TOOLSDIRECTORY:-/opt/hostedtoolcache}
  cache=${cache%/}
  for dir in "$cache"/*/; do
    dir=${dir%/}
    [ -d "$dir" ] || continue
    if ! disk_kept "$dir"; then
      printf '%s\n' "$dir"
      continue
    fi
    for ver in "$dir"/*/; do
      ver=${ver%/}
      [ -d "$ver" ] && ! disk_kept "$ver" && printf '%s\n' "$ver"
    done
  done
  return 0
}

cmd_disk() {
  if [ "$(input FREE_DISK)" != true ]; then
    note "free-disk is false: leaving the runner's disk as it is"
    return
  fi
  # GitHub's own Ubuntu images set ImageOS; a larger runner's custom image
  # need not, and a container job runs in the job's container, not on the host.
  if [ "${RUNNER_ENVIRONMENT:-}" != github-hosted ] || [ "${RUNNER_OS:-}" != Linux ] ||
    [[ ${ImageOS:-} != ubuntu* ]] || [ -f "${RYSTIC_FREE_DISK_ROOT:-}/.dockerenv" ]; then
    note "not a GitHub-hosted Linux runner on GitHub's own image: leaving its disk as it is"
    return
  fi
  local sudo targets
  read -ra sudo <<<"${RYSTIC_FREE_DISK_SUDO-sudo -n}"
  if [ "${#sudo[@]}" -gt 0 ] && ! "${sudo[@]}" true 2>/dev/null; then
    note "no passwordless sudo: leaving the runner's disk as it is"
    return
  fi
  targets=$(disk_targets)
  note "free disk before: $(disk_free)"
  if [ -z "$targets" ]; then
    note "nothing preinstalled to delete"
    return
  fi
  printf '%s\n' "$targets" >"$STATE/disk-targets"
  note "deleting: $(tr '\n' ' ' <"$STATE/disk-targets")"
  # In the background, eight at a time and a level down, so the biggest tree
  # (the Android SDK) splits; its own session and no shared output, so the
  # step ends without it. up waits for its done file while disk is short.
  # Its own done file, so a deletion an earlier use of the action left
  # running never marks this one done.
  local done_file
  done_file=$STATE/disk-done-$$-$RANDOM
  state_set disk_done "$done_file"
  state_set disk pending
  # shellcheck disable=SC2016 # the inner bash expands these
  local script='
    while IFS= read -r t; do
      find "$t" -mindepth 1 -maxdepth 2 -print0 2>/dev/null
    done <"$1" | xargs -0 -n 16 -P 8 "${@:3}" rm -rf
    while IFS= read -r t; do "${@:3}" rm -rf "$t"; done <"$1"
    touch "$2"'
  if command -v setsid >/dev/null; then
    setsid bash -c "$script" disk "$STATE/disk-targets" "$done_file" ${sudo[@]+"${sudo[@]}"} >"$STATE/disk.log" 2>&1 </dev/null &
  else
    bash -c "$script" disk "$STATE/disk-targets" "$done_file" ${sudo[@]+"${sudo[@]}"} >"$STATE/disk.log" 2>&1 </dev/null &
  fi
  note "deleting in the background: up waits for it only while the free disk is under ${FREE_DISK_FLOOR_GB} GB"
}

# disk_wait SECONDS [FLOOR_GB]: waits for disk's deletion, and logs the free
# disk after it. Returns 1 when it is still running at SECONDS, and 2 at once
# while it runs with FLOOR_GB or more free.
disk_wait() {
  [ "$(state_get disk)" = pending ] || return 0
  local i=0 free
  while [ ! -f "$(state_get disk_done)" ]; do
    if [ -n "${2:-}" ] && free=$(disk_free_kb) && [[ $free =~ ^[0-9]+$ ]] && [ "$free" -ge $(($2 * 1048576)) ]; then return 2; fi
    [ "$i" -lt "$1" ] || return 1
    sleep 1
    i=$((i + 1))
  done
  state_set disk finished
  note "free disk after: $(disk_free)"
}

cmd_install() {
  local version began
  began=$(now_ms)
  version=$(input RYSTIC_VERSION)
  version=${version:-latest}
  mkdir -p "$BIN"
  if [[ $version =~ $PRERELEASE ]]; then
    install_prerelease "$version"
  else
    curl -fsSL --retry 3 "$INSTALL_URL" -o "$STATE/install.sh" || die "cannot download $INSTALL_URL"
    if ! RYSTIC_VERSION=$version RYSTIC_BIN=$BIN RYSTIC_NO_LOGIN=1 CI=1 sh "$STATE/install.sh" >"$STATE/install.log" 2>&1; then
      cat "$STATE/install.log"
      die "installing rystic $version failed (see the lines above)"
    fi
    grep '^installed rystic' "$STATE/install.log" || true
  fi
  save_cli
  [ -z "${GITHUB_PATH:-}" ] || echo "$BIN" >>"$GITHUB_PATH"
  state_set install_ms $(($(now_ms) - began))
}

# now_ms: the time in milliseconds, or in whole seconds' worth where date
# cannot print nanoseconds.
now_ms() {
  local ms
  ms=$(date +%s%3N)
  [[ $ms =~ ^[0-9]+$ ]] || ms=$(($(date +%s) * 1000))
  printf '%s' "$ms"
}

# save_cli: saves the installed CLI's version and commit for post, or nothing.
# Best effort, and bounded: the CLI also asks Docker what runs.
save_cli() {
  local cli limit=()
  if command -v timeout >/dev/null; then limit=(timeout 30); elif command -v gtimeout >/dev/null; then limit=(gtimeout 30); fi
  cli=$(${limit[@]+"${limit[@]}"} "$BIN/rystic" version --json 2>/dev/null </dev/null | jq -ce '.data.cli
    | {version: (.version | strings | select(test("^[0-9A-Za-z.+-]{1,64}$")))}
      + (.commit | if type == "string" and test("^[0-9a-f]{7,40}$") then {commit: .} else {} end)' 2>/dev/null) || cli=''
  if [ -n "$cli" ]; then state_set cli "$cli"; else rm -f "$STATE/vars/cli"; fi
}

# app_token WHAT: sets APP_TOKEN to the job's OIDC token for RESULTS_AUDIENCE,
# masked, or fails saying why there is none; WHAT names what it is for.
app_token() {
  has_oidc || die "$1 needs the job's OIDC token: grant the job permissions: id-token: write"
  APP_TOKEN=$(oidc_token "$RESULTS_AUDIENCE") || APP_TOKEN=''
  [ -n "$APP_TOKEN" ] || die "GitHub gave the job no OIDC token for $RESULTS_AUDIENCE, which $1 needs. Try the run again."
  echo "::add-mask::$APP_TOKEN"
}

# build_get TOKEN VERSION FILE OUT: downloads FILE of prerelease build VERSION
# to OUT. The route answers with a redirect to the file, followed with no
# token; a 404 or 410 fails with what it means, never a body's markup.
build_get() {
  local answer status location url=$BUILDS_URL/$2/$3 message
  answer=$(printf 'header = "Authorization: Bearer %s"\n' "$1" |
    curl -sS --max-time 60 --retry 2 --config - -o "$4" -w '%{http_code} %{redirect_url}' "$url" 2>/dev/null) || answer=000
  status=${answer%% *} location=${answer#* }
  case $status in
    301 | 302 | 303 | 307 | 308)
      [[ $location =~ ^https?:// ]] || die "$BUILDS_URL answered $3 of rystic $2 with no place to download it from"
      curl -fsS --max-time 900 --retry 3 -o "$4" "$location" 2>/dev/null || die "downloading $3 of rystic $2 failed. Try the run again."
      ;;
    200) ;;
    404)
      [[ $3 == manifest.json ]] || die "rystic $2 has no $3"
      die "rystic version $2 does not exist"
      ;;
    410)
      message=$(jq -r '(.message // .error) | strings' "$4" 2>/dev/null) || message=$(head -c 500 "$4")
      die "$(one_line "${message:-rystic version $2 is no longer available}")"
      ;;
    000) die "could not reach $BUILDS_URL to download rystic $2. Try the run again." ;;
    *) die "$BUILDS_URL did not give $3 of rystic $2 (HTTP $status). Try the run again." ;;
  esac
}

sha256_of() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | awk '{ print $1 }'; }

# build_check MANIFEST NAME FILE: FILE is the manifest's file NAME, by its sha256.
build_check() {
  local want
  want=$(jq -r --arg n "$2" '[.files[]? | objects | select(.name == $n) | .sha256 | strings][0] // empty' "$1" 2>/dev/null) || want=''
  [[ $want =~ ^[0-9a-f]{64}$ ]] || die "the manifest of rystic $(jq -r .version "$1") does not list $2"
  [ "$(sha256_of "$3")" = "$want" ] || die "the downloaded $2 does not match the sha256 its manifest lists. Try the run again."
}

# install_prerelease VERSION: installs prerelease build VERSION's CLI, and
# keeps its manifest for up.
install_prerelease() {
  local v=$1 dir=$STATE/prerelease out
  app_token "rystic-version $v"
  rm -rf "$dir" && mkdir -p "$dir"
  build_get "$APP_TOKEN" "$v" manifest.json "$dir/manifest.json"
  jq -e --arg v "$v" '.version == $v and (.files | type == "array") and ((.simulators // []) | type == "array")' "$dir/manifest.json" >/dev/null 2>&1 ||
    die "the manifest of rystic $v could not be read"
  build_get "$APP_TOKEN" "$v" rystic "$dir/rystic"
  build_check "$dir/manifest.json" rystic "$dir/rystic"
  chmod +x "$dir/rystic" && mv "$dir/rystic" "$BIN/rystic"
  out=$("$BIN/rystic" --version 2>&1) || die "rystic $v does not run on this runner (it is built for Linux on x86-64): $(one_line "$out")"
  note "installed rystic $v → $BIN/rystic"
  printf '%s\n' "$out"
}

# prerelease_config: rystic compose config's JSON, its errors in config.err.
# Each variable it names as required and missing, which up's env files would
# set, gets a placeholder for config alone, up to 32 and never one twice; one
# rystic, docker or a proxy reads itself never does. Only the simulators'
# image refs are read, and up interpolates its own values.
prerelease_config() {
  local placeholders=() name out
  while :; do
    out=$(env ${placeholders[@]+"${placeholders[@]}"} rystic compose --frozen --no-digest config --format json 2>"$STATE/config.err") &&
      printf '%s' "$out" && return 0
    name=$(sed -nE 's/.*required variable ([A-Za-z_][A-Za-z0-9_]*) is missing a value.*/\1/p' "$STATE/config.err" | head -n 1)
    [ -n "$name" ] && [ "${#placeholders[@]}" -lt 32 ] && [[ " ${placeholders[*]-} " != *" $name=rystic-placeholder "* ]] || return 1
    ! printf '%s' "$name" | grep -qiE '^(RYSTIC|DOCKER|COMPOSE|BUILDKIT|BUILDX)_|_PROXY$' || return 1
    note "rystic compose config runs with a placeholder for $name, which the Compose files require and rystic compose up sets" >&2
    placeholders+=("$name=rystic-placeholder")
  done
}

# prerelease_images VERSION: loads the image of each simulator prerelease
# build VERSION lists that the stack runs, tagged as each image rystic compose
# starts for it, which up then starts by tag; down removes those tags. The
# config holds the credential, so it reaches jq through a pipe, never a file.
prerelease_images() {
  local v=$1 manifest=$STATE/prerelease/manifest.json config places name image file refs ref
  jq -e '(.simulators // []) | type == "array" and all(type == "object" and (.name | type == "string")
      and (.image | type == "string") and (.file | type == "string"))' "$manifest" >/dev/null 2>&1 ||
    die "the manifest of rystic $v lists a simulator it cannot read"
  config=$(prerelease_config) || {
    cat "$STATE/config.err"
    die "rystic compose config failed, so the images of rystic $v's simulators could not be placed (see the lines above)"
  }
  # One line per simulator the stack runs: its name, image, file and each image rystic compose starts for it.
  places=$(printf '%s' "$config" | jq -nr --slurpfile m "$manifest" '[inputs] | if length != 1 then error("not one document") else .[0] end
    | if (.services | type) != "object" then error("no services") else . end
    | [.services[] | objects | {image: .image, product: ((.labels // {})
        | if type == "object" then .["ai.rystic.product"]
          elif type == "array" then (map(strings | select(startswith("ai.rystic.product=")) | ltrimstr("ai.rystic.product="))[0])
          else null end)}] as $services
    | ($m[0].simulators // [])[] as $s
    | [$services[] | select(.product == $s.name + "-twin" or .product == $s.name) | .image] | unique
    | if length == 0 then empty elif all(type == "string") then [$s.name, $s.image, $s.file, join(" ")] | @tsv else error("an image is not named") end' 2>/dev/null) ||
    die "the output of rystic compose config could not be read, so the images of rystic $v's simulators could not be placed"
  while IFS=$'\t' read -r name image file refs; do
    [ -n "$name" ] || continue
    [[ $name =~ ^[a-z0-9][a-z0-9-]*$ && $file =~ ^images/[a-z0-9][a-z0-9-]*\.tar\.gz$ && $image =~ ^[a-z0-9][a-z0-9._/-]*:[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] ||
      die "the manifest of rystic $v lists a simulator it cannot place"
    [[ $refs =~ ^[A-Za-z0-9._/:@\ -]+$ ]] || die "rystic compose names an image for the $name simulator that docker cannot tag: $(one_line "$refs")"
    [[ $refs != *rystic-placeholder* ]] || die "rystic compose names an image for the $name simulator from a placeholder: $(one_line "$refs")"
    for ref in $refs; do
      [[ $ref != *@* ]] || die "rystic compose pins $ref by digest, so the $name simulator of rystic $v cannot take its place"
    done
    # A token per file: one lasts minutes, and an image can take as long.
    app_token "rystic-version $v"
    build_get "$APP_TOKEN" "$v" "$file" "$STATE/prerelease/image.tar.gz"
    build_check "$manifest" "$file" "$STATE/prerelease/image.tar.gz"
    docker load -i "$STATE/prerelease/image.tar.gz" </dev/null >/dev/null || die "docker could not load the $name simulator's image of rystic $v"
    rm -f "$STATE/prerelease/image.tar.gz"
    docker image inspect "$image" </dev/null >/dev/null 2>&1 || die "the $name simulator's image file of rystic $v holds no $image"
    printf '%s\n' "$image" >>"$STATE/prerelease/tags"
    for ref in $refs; do
      docker tag "$image" "$ref" </dev/null || die "docker could not tag $image as $ref"
      printf '%s\n' "$ref" >>"$STATE/prerelease/tags"
      note "the $name simulator runs rystic $v's image, as $ref"
    done
  done <<<"$places"
}

# untag_prerelease: removes the tags prerelease_images made, so a runner that
# stays up never starts a prerelease image for a released one.
untag_prerelease() {
  local tag
  [ -f "$STATE/prerelease/tags" ] && command -v docker >/dev/null || return 0
  while IFS= read -r tag; do
    [ -z "$tag" ] || docker rmi "$tag" </dev/null >/dev/null 2>&1 || true
  done <"$STATE/prerelease/tags"
  rm -f "$STATE/prerelease/tags"
}

cmd_login() {
  [ "$(state_get credential)" != exchange ] || exchange_key
  if ! command -v docker >/dev/null; then
    case $(state_get mode) in
      compose) die "docker is not installed on this runner, and a compose-file needs it" ;;
      rystic-compose) die "docker is not installed on this runner, and rystic compose needs it" ;;
    esac
    note "docker is not installed: skipping the registry login (a stack-file's native simulators do not need it)"
    return
  fi
  local err secret user
  private_docker_config
  if [ -z "${DOCKER_HOST:-}" ]; then
    state_set docker_host "$(runner_docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)"
  fi
  # The user names the credential: -u license, or -u token for an API key.
  user=$(credential_user) secret=$(credential_secret)
  if ! err=$(printf '%s' "$secret" | docker login "$REGISTRY" -u "$user" --password-stdin 2>&1); then
    die "docker login to $REGISTRY refused the $user (expired, revoked, or not a current one?): ${err//"$secret"/<$user>}"
  fi
  note "docker logged in to $REGISTRY"
}

# private_docker_config: a private config keeps the credential off the
# runner's own. It starts from the runner's registry logins, so a Compose
# file's other images still pull, but not its credential store, which would
# keep the credential past the run.
private_docker_config() {
  local runner_config=${RUNNER_DOCKER_CONFIG:-$HOME/.docker}
  mkdir -p "$DOCKER_CONFIG"
  if [ -d "$runner_config/cli-plugins" ] && [ ! -e "$DOCKER_CONFIG/cli-plugins" ]; then
    ln -s "$runner_config/cli-plugins" "$DOCKER_CONFIG/cli-plugins"
  fi
  if [ -f "$runner_config/config.json" ]; then
    jq --arg r "$REGISTRY" 'del(.currentContext, .credsStore, .auths[$r]?, .credHelpers[$r]?)' \
      "$runner_config/config.json" >"$DOCKER_CONFIG/config.json" 2>/dev/null || rm -f "$DOCKER_CONFIG/config.json"
  fi
}

# exchange_key: trades the job's OIDC token at EXCHANGE_URL for a short-lived
# API key, masks it, and saves it for login and up. A refusal fails with the
# exchange's own message. A 429 is asked once more after its Retry-After, at
# most EXCHANGE_MAX_WAIT seconds; a 502, 503, 504 or no answer twice more, 2
# and 4 seconds apart. Neither token is ever printed.
exchange_key() {
  local oidc status attempt=0 wait error message link key
  local answer=$STATE/exchange-answer.json headers=$STATE/exchange-headers
  has_oidc || die "GitHub gives this job no OIDC token: grant the job permissions: id-token: write, or set a license or token"
  oidc=$(oidc_token "$EXCHANGE_AUDIENCE") || oidc=''
  [ -n "$oidc" ] || die "GitHub gave the job no OIDC token for $EXCHANGE_AUDIENCE, so there is no key to run with. Try the run again, or set a license or token."
  echo "::add-mask::$oidc"
  while :; do
    attempt=$((attempt + 1))
    status=$(
      umask 077
      printf 'header = "Authorization: Bearer %s"\n' "$oidc" |
        curl -sS --max-time 30 --config - --data '' -D "$headers" -o "$answer" -w '%{http_code}' "$EXCHANGE_URL" 2>/dev/null
    ) || status=000
    if [ "$status" = 429 ] && [ "$attempt" -lt 2 ]; then
      # Seconds; a date or a number too long to read waits the most.
      wait=$(awk -F': *' 'tolower($1) == "retry-after" { sub(/[ \t\r]+$/, "", $2); print $2 }' "$headers" 2>/dev/null | tail -n 1)
      if [ -z "$wait" ]; then
        wait=5
      elif ! [[ $wait =~ ^[0-9]{1,6}$ ]] || [ "$((10#$wait))" -gt "$EXCHANGE_MAX_WAIT" ]; then
        wait=$EXCHANGE_MAX_WAIT
      fi
      note "the exchange is rate limited: asking again in $((10#$wait)) s"
      sleep "$((10#$wait))"
      continue
    fi
    if [[ $status =~ ^(50[234]|000)$ ]] && [ "$attempt" -lt 3 ]; then
      note "the exchange did not answer (HTTP $status): asking again in $((2 * attempt)) s"
      sleep "$((2 * attempt))"
      continue
    fi
    break
  done
  rm -f "$headers"
  if [ "$status" = 200 ]; then
    key=$(jq -r '.token // empty | strings' "$answer" 2>/dev/null) || key=''
    message=$(jq -r '"for \(.org // "your organization"), until \(.expires_at // "it expires")"' "$answer" 2>/dev/null) || message=''
    rm -f "$answer"
    # A key under 8 characters would mask that text log-wide.
    [[ $key =~ ^[A-Za-z0-9_.+/=~-]{8,}$ ]] || die "the exchange at $EXCHANGE_URL answered with no key"
    echo "::add-mask::$key"
    (umask 077 && state_set exchanged_key "$key")
    note "traded the job's OIDC token for a Rystic key $(one_line "$message")"
    return
  fi
  # The code alone, so no text of the answer's starts a line of the log.
  error=$(jq -r '.error // empty | strings | select(test("^[a-z_]{1,64}$"))' "$answer" 2>/dev/null) || error=''
  message=$(jq -r '.message // empty | strings' "$answer" 2>/dev/null) || message=''
  link=$(jq -r '.link_url // empty | strings' "$answer" 2>/dev/null) || link=''
  rm -f "$answer"
  # Cut before the way to fix it is added, so a long message never cuts that.
  message=$(one_line "$message") link=$(one_line "$link")
  case $status in
    000) die "could not reach $EXCHANGE_URL to trade the job's OIDC token for a key. Try the run again, or set a license or token." ;;
    404) die "the exchange at $EXCHANGE_URL is not available (HTTP 404). Set a license or token." ;;
    5??) die "the exchange at $EXCHANGE_URL failed (HTTP $status): ${message:-the exchange is unavailable. Try the run again, or set a license or token.}" ;;
  esac
  local owner=${GITHUB_REPOSITORY_OWNER:-} org_settings=''
  [[ ! $owner =~ ^[A-Za-z0-9-]+$ ]] || org_settings=", or for an organization at https://github.com/organizations/$owner/settings/installations"
  case $error in
    not_linked) message="$message Link the installation at ${link:-https://www.rystic.ai/github/connect}" ;;
    repo_not_installed) message="$message Add the repository to the Shipyard installation at https://github.com/settings/installations$org_settings." ;;
  esac
  die "the exchange at $EXCHANGE_URL refused the job's OIDC token (HTTP $status${error:+ $error}): ${message:-no message}"
}

cmd_up() {
  local file project timeout secret rc=0
  build_cache_take
  disk_wait "$FREE_DISK_UP_WAIT" "$FREE_DISK_FLOOR_GB" || rc=$?
  case $rc in
    1) note "the disk clean-up is still running after ${FREE_DISK_UP_WAIT}s: building anyway" ;;
    2) note "free disk $(disk_free), ${FREE_DISK_FLOOR_GB} GB or more: building while the disk clean-up finishes" ;;
  esac
  file=$(state_get file) project=$(state_get project) timeout=$(input WAIT_TIMEOUT)
  secret=$(credential_secret)
  # Post, which runs last, needs the key to leave it out of what it sends.
  [ "$(input POST_RESULTS)" = true ] || rm -f "$STATE/vars/exchanged_key"
  # Only one: a simulator built for an API key refuses to start beside a license.
  unset RYSTIC_LICENSE RYSTIC_TOKEN RYSTIC_TOKEN_FILE
  if [ "$(credential_user)" = token ]; then
    export RYSTIC_TOKEN=$secret
  else
    export RYSTIC_LICENSE=$secret
  fi
  if [ "$(state_get mode)" = rystic-compose ]; then
    cmd_up_rystic_compose "$project" "$timeout"
    return
  fi
  if [ "$(state_get mode)" = compose ]; then
    # --build: a same-tag image left on a persistent runner would test old code.
    if ! docker compose -p "$project" -f "$file" up -d --wait --build --wait-timeout "$timeout"; then
      docker compose -p "$project" -f "$file" ps -a || true
      die "the Compose stack did not build or start, or did not turn healthy within $timeout s: a build's errors are in the output above, and the services' logs in the logs artifact"
    fi
    return
  fi
  local rc=0
  rystic up -d -f "$file" --json --timeout "${timeout}s" >"$STATE/up.json" || rc=$?
  if [ "$rc" != 0 ]; then
    die "rystic up exited $rc: $(jq -r '.error | if type == "object" then (.message // tostring) else (. // "no message") end' "$STATE/up.json" 2>/dev/null || cat "$STATE/up.json")"
  fi
  state_set project "$(jq -r .data.project "$STATE/up.json")"
  jq -r '.data.instances[] | "rystic-action: \(.name): \(.product) \(.version) at \(.url)"' "$STATE/up.json"
  if jq -e '.data.gateway' "$STATE/up.json" >/dev/null; then
    state_set gateway 1
    jq -r '.data.gateway | "rystic-action: the start and run commands go through the gateway (strict: \(.strict))"' "$STATE/up.json"
    # A gateway holds one policy, so strict starts it again with --strict.
    if [ "$(input STRICT)" = true ] && [ "$(jq -r .data.gateway.strict "$STATE/up.json")" != true ]; then
      rystic gateway --stop --project "$(state_get project)" >/dev/null || die "the gateway did not stop, to start again with --strict"
      rystic env --project "$(state_get project)" --strict >/dev/null || die "the gateway did not start again with --strict"
      note "the gateway started again with --strict"
    fi
  elif [ "$(input STRICT)" = true ]; then
    die "strict needs a stack-file with a service that sets intercept: true, and rystic up started no gateway. Interception in a stack file needs rystic-version 0.0.41 or newer."
  fi
}

# cmd_up_rystic_compose PROJECT TIMEOUT: starts the app's Compose files with
# the simulators rystic.yaml pins, which --frozen keeps as committed. The
# marker dates the start, so report never takes an earlier run's results.
cmd_up_rystic_compose() {
  local rc=0 version pin=()
  workdir
  export COMPOSE_PROJECT_NAME=$1
  version=$(input RYSTIC_VERSION)
  if [[ $version =~ $PRERELEASE ]]; then
    prerelease_images "$version"
    pin=(--no-digest)
  fi
  : >"$STATE/up-started"
  # up only reads the build cache; cache saves it once the results are out.
  (build_cache_env && export RYSTIC_BUILD_CACHE=read && rystic compose --frozen ${pin[@]+"${pin[@]}"} up -d --build --wait-timeout "$2") || rc=$?
  if [ "$rc" != 0 ]; then
    die "rystic compose up exited $rc: its own message is in the lines above, and the services' logs are in the logs artifact. When it names a simulator rystic.yaml lacks that the stack cannot refuse calls to, run rystic compose up on your machine and commit rystic.yaml."
  fi
  build_cache_mark
}

# build_cache_mark: after an up that only read the build cache (an older
# CLI's saves it during up), keeps up's overlay for cache. Best effort.
build_cache_mark() {
  local overlay
  overlay=$(dirname "$(state_get file)")/.rystic/docker-compose.yaml
  rm -f "$STATE/up-overlay.yaml"
  [ -n "$BUILD_CACHE_LINES" ] && grep -q 'type=gha,scope=' "$overlay" && ! grep -q 'type=gha,mode=max' "$overlay" || return 0
  cp "$overlay" "$STATE/up-overlay.yaml" 2>/dev/null || rm -f "$STATE/up-overlay.yaml"
}

# build_cache_take: what the cache step saved, into BUILD_CACHE_LINES on a
# GitHub-hosted runner, the file deleted in every mode, so start and run
# never read the token.
unset BUILD_CACHE_LINES
BUILD_CACHE_LINES=''
build_cache_take() {
  local f=$STATE/vars/build_cache_env
  [ -f "$f" ] || return 0
  [ "${RUNNER_ENVIRONMENT:-}" != github-hosted ] || BUILD_CACHE_LINES=$(cat "$f")
  rm -f "$f"
}

# build_cache_env: exports the allowed names of BUILD_CACHE_LINES, so the
# overlay gives the app's image build the cache; without them it has none.
build_cache_env() {
  local line k v
  while IFS= read -r line; do
    k=${line%%=*} v=${line#*=}
    [[ $line == *=* && " $BUILD_CACHE_VARS " == *" $k "* && -n $v ]] && export "$k=$v"
  done <<<"$BUILD_CACHE_LINES"
  return 0
}

# cmd_cache: saves the build cache an up only read (build_cache_mark), with
# rystic compose build on up's overlay and a Docker config like up's, so the
# build finds up's layers and only exports them. A build that saves nothing
# comes first: when a file start or run wrote changed what the images build
# from, a step runs again, and it saves nothing, so no such file reaches the
# cache. The token file goes in every case.
cmd_cache() {
  local overlay start changed rc=0
  build_cache_take
  [ -n "$BUILD_CACHE_LINES" ] && [ -f "$STATE/up-overlay.yaml" ] && rystic_compose_ran || return 0
  workdir
  overlay=$(dirname "$(state_get file)")/.rystic/docker-compose.yaml
  cmp -s "$STATE/up-overlay.yaml" "$overlay" || cp "$STATE/up-overlay.yaml" "$overlay"
  private_docker_config
  export COMPOSE_PROJECT_NAME
  COMPOSE_PROJECT_NAME=$(state_get project)
  start=$(now_ms)
  (build_cache_env && RYSTIC_BUILD_CACHE='read' rystic compose --progress plain build) >"$STATE/cache-check.log" 2>&1 || rc=$?
  if [ "$rc" != 0 ]; then
    tail -n 20 "$STATE/cache-check.log"
  elif ! changed=$(build_all_cached "$STATE/cache-check.log"); then
    rm -rf "$DOCKER_CONFIG"
    if [ -z "$changed" ]; then
      note "the build cache was not saved: the build that checks it showed no COPY, ADD or RUN step"
    else
      note "the build cache was not saved: a file start or run wrote changed what your images build from, so these steps ran again (list such files, and .rystic, in .dockerignore):"
      printf '%s\n' "$changed" | sort | sed 's/^/  /'
    fi
    return 0
  fi
  [ "$rc" != 0 ] || (build_cache_env && rystic compose build) || rc=$?
  rm -rf "$DOCKER_CONFIG"
  if [ "$rc" != 0 ]; then
    echo "::warning title=rystic-action::the build cache was not saved (rystic compose build exited $rc), so the next run builds with an older cache or none"
    return 0
  fi
  note "saved the build cache in $((($(now_ms) - start) / 1000)) s"
}

# build_all_cached LOG: a plain-progress build log has a COPY, ADD or RUN
# step, and took each from the cache; it prints each step that ran again.
# A step counts as cached when any of its vertices is, as ADD of a URL
# checks the URL again in a vertex of its own.
build_all_cached() {
  awk '
    /^#[0-9]+ \[([^]]* )?[0-9]+\/[0-9]+\] (COPY|ADD|RUN) / { h = substr($0, length($1) + 2); head[$1] = h; steps[h] = 1 }
    /^#[0-9]+ CACHED$/ { if ($1 in head) cached[head[$1]] = 1 }
    END { n = 0; bad = 0; for (h in steps) { n++; if (!(h in cached)) { print h; bad = 1 } } exit (n == 0 || bad) }
  ' "$1"
}

# rystic_compose_ran: rystic compose up got as far as writing its overlay.
rystic_compose_ran() {
  [ "$(state_get mode)" = rystic-compose ] && [ -f "$STATE/up-started" ] &&
    [ -f "$(dirname "$(state_get file)")/.rystic/docker-compose.yaml" ] && command -v rystic >/dev/null
}

# as_user CMD: runs CMD with bash in the working directory, without the
# license, behind the project's gateway when the stack intercepts.
as_user() {
  workdir
  # The private Docker config holds the registry login, which is the credential.
  unset RYSTIC_LICENSE INPUT_LICENSE RYSTIC_TOKEN INPUT_TOKEN DOCKER_CONFIG
  [ -z "$RUNNER_DOCKER_CONFIG" ] || export DOCKER_CONFIG=$RUNNER_DOCKER_CONFIG
  case $(state_get mode) in
    compose)
      export COMPOSE_PROJECT_NAME COMPOSE_FILE
      COMPOSE_PROJECT_NAME=$(state_get project) COMPOSE_FILE=$(state_get file)
      ;;
    rystic-compose)
      export COMPOSE_PROJECT_NAME
      COMPOSE_PROJECT_NAME=$(state_get project)
      ;;
  esac
  # The shell GitHub runs a step's run with; exec keeps the gateway's policy.
  local sh=(bash --noprofile --norc -eo pipefail -c "$1")
  [ "$(state_get gateway)" != 1 ] || exec rystic exec --project "$(state_get project)" -- "${sh[@]}"
  exec "${sh[@]}"
}

# cmd_base: on a pull request, fetches the base commit, which a depth-1
# checkout lacks, so the CLI can diff against it. Best effort: every failure
# is a notice, and the run goes on.
cmd_base() {
  case ${GITHUB_EVENT_NAME:-} in pull_request | pull_request_target) ;; *) return 0 ;; esac
  local sha root err
  sha=$(jq -r '.pull_request.base.sha // empty' "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null) || sha=''
  if ! [[ $sha =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
    echo "::notice title=rystic-action::the event file names no base commit, so it was not fetched"
    return 0
  fi
  root=$( (workdir && git rev-parse --show-toplevel) 2>/dev/null) || root=${GITHUB_WORKSPACE:-}
  if [ -z "$root" ]; then
    echo "::notice title=rystic-action::no git repository was found, so the base commit was not fetched"
    return 0
  fi
  # A checkout that already holds the commit stays whole: --depth=1 would cut its history.
  if (cd "$root" && GIT_NO_LAZY_FETCH=1 git cat-file -e "$sha^{commit}") 2>/dev/null; then
    note "the base commit $sha is already here"
    return 0
  fi
  local limit=()
  if command -v timeout >/dev/null; then limit=(timeout 120); elif command -v gtimeout >/dev/null; then limit=(gtimeout 120); fi
  if err=$(cd "$root" && GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND='ssh -o BatchMode=yes -o ConnectTimeout=30 -o ServerAliveInterval=15 -o ServerAliveCountMax=2' ${limit[@]+"${limit[@]}"} \
    git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 fetch --no-tags --depth=1 origin "$sha" 2>&1); then
    note "fetched the base commit $sha"
  else
    echo "::notice title=rystic-action::the base commit could not be fetched ($(one_line "$err")), so the CLI treats the pull request as changing the app"
  fi
  return 0
}

# The baseline: rystic compose compares a pull request's scenarios with the
# base commit's, from the results an earlier run kept as the artifact
# rystic-baseline-<tree>-<dir>, keyed by tree so a squash merge finds its pull
# request's own results, and by working directory so two apps in one
# repository never share one. Only the repository's own runs count, never a fork's.
BASELINE_PREFIX=rystic-baseline-

# baseline_name TREE: the artifact name for TREE and the working directory:
# <dir> is the first 12 hex of the SHA-256 of its path in the repository,
# "." for the root, so any path gives a short name upload-artifact accepts.
baseline_name() {
  local dir sum
  dir=$( (workdir && git rev-parse --show-prefix) 2>/dev/null) || return 1
  dir=${dir%/}
  dir=${dir:-.}
  if command -v sha256sum >/dev/null; then sum=$(printf '%s' "$dir" | sha256sum)
  elif command -v shasum >/dev/null; then sum=$(printf '%s' "$dir" | shasum -a 256)
  else return 1; fi
  [[ $sum =~ ^[0-9a-f]{64} ]] || return 1
  printf '%s%s-%s\n' "$BASELINE_PREFIX" "$1" "${sum:0:12}"
}

# baseline_missing CAUSE REASON: writes .rystic/baseline.json saying why there
# is no baseline, with a notice.
baseline_missing() {
  echo "::notice title=rystic-action::no baseline for the scenarios: $2"
  jq -n --arg c "$1" --arg r "$2" '{missing: {cause: $c, reason: $r}}' >"$BASELINE_FILE" ||
    echo "::notice title=rystic-action::$BASELINE_FILE could not be written"
}

# api_get URL OUT [SECONDS]: GETs URL with the job's token, given on stdin,
# following redirects to the download's host, which gets no token; prints the
# HTTP status, 000 for none.
api_get() {
  local code
  code=$(printf 'header = "Authorization: Bearer %s"\n' "${INPUT_GITHUB_TOKEN:-}" |
    curl -sS -L --max-time "${3:-20}" --retry 1 --max-filesize 52428800 --config - \
      -H 'Accept: application/vnd.github+json' -o "$2" -w '%{http_code}' "$1" 2>/dev/null) || true
  printf '%s' "${code:0:3}" | grep -x '[0-9][0-9][0-9]' || echo 000
}

# cmd_baseline: on a pull request with rystic compose, finds the base commit's
# saved results and writes .rystic/baseline.json beside the CLI's results:
# the baseline, or why there is none. Never fails the run.
cmd_baseline() {
  [ "$(state_get mode)" = rystic-compose ] || return 0
  local dir sha tree name repo_id api status list pick run_id dl=$STATE/baseline-dl
  dir=$(dirname "$(state_get file)")/.rystic
  BASELINE_FILE=$dir/baseline.json
  # A kept workspace's file from an earlier pull request is never this run's.
  case ${GITHUB_EVENT_NAME:-} in pull_request | pull_request_target) ;; *) rm -f "$BASELINE_FILE" 2>/dev/null || true; return 0 ;; esac
  if ! { mkdir -p "$dir" && rm -f "$BASELINE_FILE"; }; then
    echo "::notice title=rystic-action::$dir could not be written, so no baseline was looked up"
    return 0
  fi
  sha=$(jq -r '.pull_request.base.sha // empty' "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null) || sha=''
  if ! [[ $sha =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] ||
    ! tree=$( (workdir && GIT_NO_LAZY_FETCH=1 git cat-file -e "$sha^{commit}" && git rev-parse --verify -q "$sha^{tree}") 2>/dev/null) ||
    ! [[ $tree =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
    baseline_missing not_fetched "The pull request's base commit was not fetched, so its earlier results could not be looked up."
    return 0
  fi
  if ! name=$(baseline_name "$tree"); then
    baseline_missing no_run "The working directory's place in the repository could not be read, so the base commit's earlier results could not be looked up."
    return 0
  fi
  repo_id=$(jq -r '.repository.id // empty' "$GITHUB_EVENT_PATH" 2>/dev/null) || repo_id=''
  repo_id=${repo_id:-${GITHUB_REPOSITORY_ID:-}}
  if ! [[ $repo_id =~ ^[0-9]+$ ]] || [ -z "${GITHUB_REPOSITORY:-}" ]; then
    baseline_missing no_run "The run does not name its repository, so the base commit's earlier results could not be looked up."
    return 0
  fi
  api=${GITHUB_API_URL:-https://api.github.com}/repos/$GITHUB_REPOSITORY
  rm -rf "$dl" && mkdir -p "$dl"
  status=$(api_get "$api/actions/artifacts?name=$name&per_page=100" "$dl/list.json")
  case $status in
    401 | 403)
      baseline_missing no_permission "The workflow cannot read this repository's earlier runs: add actions: read to its permissions."
      return 0
      ;;
    404)
      baseline_missing no_run "GitHub found no repository $GITHUB_REPOSITORY that the github-token input can see."
      return 0
      ;;
    2??) ;;
    *)
      baseline_missing no_run "GitHub did not list the earlier runs' results (HTTP $status)."
      return 0
      ;;
  esac
  # The newest unexpired artifact of a run in this repository from this repository.
  if ! list=$(jq -ce --argjson id "$repo_id" '[.artifacts[] | objects
      | select(.workflow_run.repository_id == $id and .workflow_run.head_repository_id == $id)]
      | {live: (map(select(.expired == false)) | sort_by(.created_at) | reverse), expired: map(select(.expired != false)) | length}' "$dl/list.json" 2>/dev/null); then
    baseline_missing no_run "GitHub's list of the earlier runs' results could not be read."
    return 0
  fi
  if ! pick=$(jq -ce '.live[0] // empty' <<<"$list"); then
    if [ "$(jq -r .expired <<<"$list")" != 0 ]; then
      baseline_missing expired "The results of the base commit's earlier run have expired."
    else
      baseline_missing no_run "No earlier run of this repository kept results for the base commit."
    fi
    return 0
  fi
  run_id=$(jq -r '.workflow_run.id // empty' <<<"$pick")
  status=$(api_get "$(jq -r '.archive_download_url // empty' <<<"$pick")" "$dl/artifact.zip" 60)
  if [[ $status != 2?? ]] || ! unzip -p "$dl/artifact.zip" results.json >"$dl/results.json" 2>/dev/null ||
    ! jq -e 'type == "object"' "$dl/results.json" >/dev/null 2>&1; then
    baseline_missing no_run "The base commit's earlier results could not be read."
    rm -rf "$dl"
    return 0
  fi
  # The run's event and page; a run that cannot be read leaves them null.
  [[ $run_id =~ ^[0-9]+$ ]] && [[ $(api_get "$api/actions/runs/$run_id" "$dl/run.json") == 2?? ]] &&
    jq -e 'type == "object"' "$dl/run.json" >/dev/null 2>&1 || echo '{}' >"$dl/run.json"
  if jq -n --arg tree "$tree" --argjson pick "$pick" --slurpfile run "$dl/run.json" --slurpfile results "$dl/results.json" \
    '{baseline: {tree: $tree, commit: ($pick.workflow_run.head_sha // $run[0].head_sha),
      event: $run[0].event, run_url: $run[0].html_url, results: $results[0]}}' >"$BASELINE_FILE"; then
    note "baseline for the scenarios: the results of $(jq -r '.baseline.run_url // .baseline.commit' "$BASELINE_FILE")"
  else
    baseline_missing no_run "The base commit's earlier results could not be read."
  fi
  rm -rf "$dl"
}

# cmd_save: after a push run, or a pull request run from the repository
# itself, names the artifact that keeps this run's scenario results as the
# baseline of its tree, and copies them for its upload. A fork's are never kept.
cmd_save() {
  local tree name out=$STATE/baseline/results.json
  rm -rf "$STATE/baseline"
  case ${GITHUB_EVENT_NAME:-} in
    push) ;;
    pull_request)
      jq -e '(.repository.id | type == "number") and .pull_request.head.repo.id == .repository.id' "${GITHUB_EVENT_PATH:-/dev/null}" >/dev/null 2>&1 || return 0
      ;;
    *) return 0 ;;
  esac
  jq -e '.scenarios | type == "object"' "$STATE/results.json" >/dev/null 2>&1 || return 0
  if ! tree=$( (workdir && git rev-parse --verify -q 'HEAD^{tree}') 2>/dev/null) || ! [[ $tree =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
    echo "::notice title=rystic-action::no git commit was found, so this run's results are not kept as a baseline"
    return 0
  fi
  mkdir -p "$STATE/baseline" && cp "$STATE/results.json" "$out" || return 0
  if ! name=$(baseline_name "$tree"); then
    echo "::notice title=rystic-action::the working directory's place in the repository could not be read, so this run's results are not kept as a baseline"
    return 0
  fi
  [ -z "${GITHUB_OUTPUT:-}" ] || printf 'name=%s\n' "$name" >>"$GITHUB_OUTPUT"
  note "keeping this run's scenario results as $name"
}

cmd_start() {
  if [ -n "$(input START)" ]; then
    mkdir -p "$LOGS"
    # Its own session and process group, so down stops whatever it started;
    # macOS has no setsid command, and perl's does the same.
    if command -v setsid >/dev/null; then
      setsid bash "$0" __app >"$LOGS/app.log" 2>&1 </dev/null &
    else
      perl -e 'use POSIX; POSIX::setsid(); exec @ARGV or die "exec: $!"' bash "$0" __app >"$LOGS/app.log" 2>&1 </dev/null &
    fi
    APP_PID=$!
    state_set app_pid "$APP_PID"
    note "started the app (pid $APP_PID); its output is app.log in the logs artifact"
  fi
  cmd_wait
}

app_output() {
  echo "--- the app's output, last 50 lines ---"
  tail -n 50 "$LOGS/app.log" || true
}

cmd_wait() {
  local url timeout err status
  url=$(input WAIT_FOR) timeout=$(input WAIT_TIMEOUT)
  timeout=${timeout:-$WAIT_TIMEOUT_DEFAULT}
  [ -n "$url" ] || return 0
  local deadline=$((SECONDS + timeout))
  while :; do
    if err=$(curl -fsS -o /dev/null --max-time 5 "$url" 2>&1); then
      note "$url answered"
      return 0
    fi
    # A start command that exits 0 may have put the app in the background.
    if [ -n "${APP_PID:-}" ] && ! kill -0 "$APP_PID" 2>/dev/null; then
      status=0
      wait "$APP_PID" || status=$?
      if [ "$status" != 0 ]; then
        app_output
        die "the app exited with status $status before $url answered"
      fi
      APP_PID=
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      [ ! -f "$LOGS/app.log" ] || app_output
      die "wait-for: $url did not answer within $timeout s (last error: $err)"
    fi
    sleep 1
  done
}

cmd_logs() {
  # Two uses in one run, a matrix's legs among them, need two artifact names;
  # the name goes out first, so a failure below never leaves the default.
  local name
  # The free disk after the clean-up, when up built without waiting for it.
  disk_wait 0 || true
  name=$(input LOGS_NAME)
  [ -n "$name" ] || name=rystic-logs-${GITHUB_JOB:-job}-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
  [ -z "${GITHUB_OUTPUT:-}" ] || echo "name=$name" >>"$GITHUB_OUTPUT"
  # Compose reads the file's credential variable; empty keeps it from warning.
  export RYSTIC_LICENSE=${RYSTIC_LICENSE-} RYSTIC_TOKEN=${RYSTIC_TOKEN-}
  mkdir -p "$LOGS"
  local mode project file
  mode=$(state_get mode) project=$(state_get project) file=$(state_get file)
  if [ "$mode" = compose ] && command -v docker >/dev/null; then
    { docker compose -p "$project" -f "$file" ps -a; echo; docker compose -p "$project" -f "$file" logs --no-color --timestamps; } \
      >"$LOGS/compose.log" 2>&1 || true
  fi
  if [ "$mode" = stack ] && [ -n "$project" ] && command -v rystic >/dev/null; then
    rystic ps --project "$project" >"$LOGS/rystic-ps.txt" 2>&1 || true
  fi
  if rystic_compose_ran; then
    (workdir && export COMPOSE_PROJECT_NAME=$project &&
      { rystic compose ps -a; echo; rystic compose logs --no-color --timestamps; }) >"$LOGS/compose.log" 2>&1 || true
    # Only a folder this run wrote: a kept workspace may hold an older run's.
    local sl
    sl=$(dirname "$file")/.rystic/scenario-logs
    [ -d "$sl" ] && ! [ "$sl" -ot "$STATE/up-started" ] && { cp -R "$sl" "$LOGS/scenario-logs" || true; }
  fi
  # The simulators' logs, and the gateway's under gateway/.
  if [ -d "$RYSTIC_HOME/run" ]; then
    (cd "$RYSTIC_HOME/run" && find . -name '*.log' | while read -r f; do
      mkdir -p "$LOGS/rystic/$(dirname "$f")" && cp "$f" "$LOGS/rystic/$f"
    done) || true
  fi
  note "logs: $(cd "$LOGS" && find . -type f | sed 's|^\./||' | sort | tr '\n' ' ')"
}

cmd_down() {
  export RYSTIC_LICENSE=${RYSTIC_LICENSE-} RYSTIC_TOKEN=${RYSTIC_TOKEN-}
  local pid mode project file
  pid=$(state_get app_pid) mode=$(state_get mode) project=$(state_get project) file=$(state_get file)
  if [ -n "$pid" ]; then
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  fi
  if [ "$mode" = compose ] && command -v docker >/dev/null; then
    # --rmi local: the images this run built, named for its own project.
    docker compose -p "$project" -f "$file" down -v --remove-orphans --rmi local ||
      echo "::warning title=rystic-action::the Compose stack's teardown failed; its containers may still run on this runner"
  fi
  # down prints the gap report and writes .rystic/results.json.
  if rystic_compose_ran; then
    (workdir && COMPOSE_PROJECT_NAME=$project rystic compose down -v --remove-orphans --rmi local) ||
      echo "::warning title=rystic-action::rystic compose down failed; the stack's containers may still run on this runner"
  fi
  untag_prerelease
  if [ "$mode" = stack ] && command -v rystic >/dev/null; then
    if [ -n "$project" ]; then
      rystic down --project "$project" || echo "::warning title=rystic-action::rystic down failed; simulators may still run on this runner"
      [ "$(state_get gateway)" != 1 ] || rystic gateway --stop --project "$project" >/dev/null 2>&1 || true
    else
      # up failed before it named the project: stop whatever the file started.
      rystic down -f "$file" >/dev/null 2>&1 || true
    fi
  fi
  if command -v docker >/dev/null && [ -d "$DOCKER_CONFIG" ]; then docker logout "$REGISTRY" >/dev/null 2>&1 || true; fi
  rm -rf "$DOCKER_CONFIG" "$STATE/vars/build_cache_env"
  [ "$(input POST_RESULTS)" = true ] || rm -f "$STATE/vars/exchanged_key"
}

# cmd_report: the outcome (passed, failed or cancelled) and the first step of
# install, login, up, start and run that did not succeed, from OUTCOME_<STEP>.
# It adds both, and the install's seconds under timings, to the results
# rystic compose wrote in this run, or to empty ones, and writes them to
# $STATE/results.json, the step outputs and the job summary.
cmd_report() {
  local outcome=passed failing='' pair mode cli='' results='' fresh='' out=$STATE/results.json install_ms
  for pair in "install:${OUTCOME_INSTALL:-}" "login:${OUTCOME_LOGIN:-}" "up:${OUTCOME_UP:-}" "start:${OUTCOME_START:-}" "run:${OUTCOME_RUN:-}"; do
    [ "${pair#*:}" != success ] || continue
    failing=${pair%%:*}
    if [ "${pair#*:}" = failure ]; then outcome=failed; else outcome=cancelled; fi
    break
  done
  mode=$(state_get mode)
  if [ "$mode" = rystic-compose ]; then
    cli=$(dirname "$(state_get file)")/.rystic/results.json
    if [ -f "$cli" ] && [ -f "$STATE/up-started" ] && [ "$cli" -nt "$STATE/up-started" ]; then
      if results=$(jq -ce -s 'if length == 1 and (.[0] | type == "object") and .[0].schema == 1
          and (.[0].simulators | type == "array") and (.[0].gateway | type == "object")
          and (.[0].gateway.refused_hosts | type == "array")
          then .[0] else error("not a results file") end' "$cli" 2>/dev/null); then
        fresh=1
      else
        results=''
        echo "::warning title=rystic-action::$cli is not a schema 1 results file, so the report leaves the simulators' counts out"
      fi
    fi
  fi
  results=${results:-'{"schema":1,"simulators":[],"gateway":{"tallied":false}}'}
  install_ms=''
  [ "${OUTCOME_INSTALL:-}" != success ] || install_ms=$(state_get install_ms)
  [[ $install_ms =~ ^[0-9]+$ ]] || install_ms=''
  jq --arg o "$outcome" --arg s "$failing" --arg ms "$install_ms" '. + {outcome: $o, failing_step: (if $s == "" then null else $s end)}
    | if $ms == "" or ((.timings | type) as $t | $t != "object" and $t != "null") then . else .timings.install_seconds = (($ms | tonumber) / 100 | round) / 10 end' <<<"$results" >"$out"
  # Each teardown replaces the file whole, so the outcome joins this run's counts only.
  if [ -n "$fresh" ] && ! { cp "$out" "$cli.tmp" && mv "$cli.tmp" "$cli"; }; then
    echo "::warning title=rystic-action::the outcome could not be added to $cli"
  fi
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf 'outcome=%s\nfailing-step=%s\nresults=%s\n' "$outcome" "$failing" "$out" >>"$GITHUB_OUTPUT"
  fi
  note "outcome: $outcome${failing:+ at $failing}; results: $out"
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
  report_summary "$outcome" "$failing" "$out" >>"$GITHUB_STEP_SUMMARY" ||
    echo "::warning title=rystic-action::the job summary could not be written"
}

# report_summary OUTCOME FAILING FILE: the job summary's Markdown for the
# results in FILE, as `rystic compose summary` prints it: the text the
# Shipyard check shows, from the same renderer. A CLI whose help does not
# name summary is never asked, since it would hand the word to docker
# compose. Then, with no CLI, or when it fails, the summary is the outcome.
report_summary() {
  local started secs='' md='' status=0 note='' help
  started=$(state_get started)
  [[ $started =~ ^[0-9]+$ ]] && secs=$(($(date +%s) - started))
  if ! command -v rystic >/dev/null; then
    status=none
  elif ! help=$(rystic help --json compose 2>/dev/null) || ! jq -e '.data.commands | type == "array"' >/dev/null 2>&1 <<<"$help"; then
    status=help note="This rystic CLI could not say whether it writes the full summary; rystic-version latest does."
    echo "::warning title=rystic-action::rystic help failed, so the job summary shows the outcome alone" >&2
  elif ! names_summary <<<"$help"; then
    status=old note="This rystic CLI is older than the one that writes the full summary; set rystic-version to latest for it."
  else
    md=$(rystic compose summary ${secs:+--seconds "$secs"} "$3" 2>/dev/null) || status=$?
    if [ "$status" != 0 ]; then
      echo "::warning title=rystic-action::rystic compose summary exited $status, so the job summary shows the outcome alone" >&2
    elif [ -z "$md" ]; then
      status=empty
      echo "::warning title=rystic-action::rystic compose summary printed nothing, so the job summary shows the outcome alone" >&2
    fi
  fi
  if [ "$status" = 0 ]; then
    printf '%s\n' "$md"
  else
    echo "### ⚓ Shipyard: $1${2:+ at $2}"
    [ -z "$note" ] || printf '\n%s\n' "$note"
  fi
  echo
  echo "The full results are results.json in the run's results artifact."
}

# names_summary: the `rystic help --json compose` on stdin names `compose
# summary` in compose's args.
names_summary() {
  jq -e '[.data.commands[]? | select(.name == "compose") | .args | strings | contains("| summary [")] | any' >/dev/null 2>&1
}

# has_scenarios DIR: DIR is there, or its parent is no folder the action can
# enter, and DIR is not a readable folder holding only entries starting with
# a dot. rystic compose scenarios then runs each scenario, or says why not.
has_scenarios() {
  local e up
  if ! [ -e "$1" ] && ! [ -L "$1" ]; then
    up=$(dirname "$1")
    { [ -e "$up" ] || [ -L "$up" ]; } && ! { [ -d "$up" ] && [ -x "$up" ]; }
    return
  fi
  { [ -d "$1" ] && [ -r "$1" ] && [ -x "$1" ]; } || return 0
  for e in "$1"/*; do
    if [ -e "$e" ] || [ -L "$e" ]; then return 0; fi
  done
  return 1
}

# test_command: the run input, and with scenarios, rystic compose scenarios
# after it, taking its exit as the app's tests' when run is set. The
# scenarios run only when rystic/scenarios/ beside rystic.yaml holds one and
# run does not call them itself; each case that runs none is a notice.
test_command() {
  local run dir ran='only run ran'
  run=$(input RUN)
  [ -n "$run" ] || ran='nothing ran'
  if [ "$(input SCENARIOS)" != true ]; then
    printf '%s' "$run"
    return
  fi
  dir=$(dirname "$(state_get file)")/rystic/scenarios
  if [[ $run =~ $SCENARIOS_CALL ]]; then
    echo "::notice title=rystic-action::run calls rystic compose scenarios itself, so the action runs no scenarios of its own" >&2
    printf '%s' "$run"
  elif ! has_scenarios "$dir"; then
    echo "::notice title=rystic-action::rystic/scenarios/ holds no scenario yet, so $ran. A scenario runs here once its folder is in rystic/scenarios/." >&2
    printf '%s' "$run"
  elif [ -z "$run" ]; then
    printf 'rystic compose scenarios'
  else
    # shellcheck disable=SC2016 # expanded by the shell as_user starts
    printf 'set +e; ( set -e\n%s\n); app=$?; rystic compose scenarios --app-exit "$app"; sc=$?; [ "$app" -eq 0 ] || exit "$app"; exit "$sc"' "$run"
  fi
}

# cmd_test: runs test_command, with its status. With post-results its
# output, stderr too, also goes to $STATE/test.log through tee on a FIFO. Only
# the command is waited for: a process it leaves running holds the FIFO open,
# so tee gets 5 seconds to finish, then is left to the runner's cleanup, and
# the log's length then is all post reads. Without a FIFO it runs as without
# post-results.
cmd_test() {
  local fifo=$STATE/test.fifo status=0 tee_pid cmd
  cmd=$(test_command)
  if [ "$(input POST_RESULTS)" = true ] && ! { rm -rf "$fifo" && mkfifo "$fifo"; } 2>/dev/null; then
    echo "::warning title=rystic-action::no FIFO could be made in $STATE, so the test's output will not be posted"
  fi
  if [ ! -p "$fifo" ]; then
    as_user "$cmd"
    return
  fi
  tee "$STATE/test.log" <"$fifo" &
  tee_pid=$!
  (as_user "$cmd") >"$fifo" 2>&1 || status=$?
  for _ in 1 2 3 4 5; do
    kill -0 "$tee_pid" 2>/dev/null || break
    sleep 1
  done
  state_set test_log_bytes "$(wc -c <"$STATE/test.log" 2>/dev/null | tr -d ' ' || echo 0)"
  rm -f "$fifo"
  return "$status"
}

# cmd_post: with post-results, sends the outcome and failing step report
# wrote, the end of the test's output, the run's length, the CLI's version and
# commit install saved, and results.json to
# the Shipyard GitHub App, which posts a check and a pull request comment. It
# authenticates with the job's GitHub OIDC token, which it masks, so the
# workflow holds no secret. Every failure is a warning.
cmd_post() {
  [ "$(input POST_RESULTS)" = true ] || return 0
  local results=$STATE/results.json payload=$STATE/post.json answer=$STATE/post-answer.json
  local tok status started duration=null bytes
  # The credential in each form check masks, under names post_payload leaves
  # out; the exchanged key goes from disk once read.
  local lic=''
  RYSTIC_ACTION_EXCHANGED_TOKEN=$(state_get exchanged_key)
  rm -f "$STATE/vars/exchanged_key"
  RYSTIC_ACTION_TOKEN=$(token)
  RYSTIC_ACTION_LICENSE_RAW=$(license_raw | tr -d '[:space:]')
  lic=$(license_json "$(license_raw)") || lic=''
  RYSTIC_ACTION_LICENSE=$lic
  RYSTIC_ACTION_LICENSE_FIELDS=$( [ -z "$lic" ] || jq -r '.payload, .signature' <<<"$lic")
  export RYSTIC_ACTION_EXCHANGED_TOKEN RYSTIC_ACTION_TOKEN RYSTIC_ACTION_LICENSE_RAW RYSTIC_ACTION_LICENSE RYSTIC_ACTION_LICENSE_FIELDS
  if ! has_oidc; then
    echo "::warning title=rystic-action::post-results needs permissions: id-token: write in the job, and GitHub gives no token to a pull request from a fork, so the results were not posted"
    return 0
  fi
  if ! jq -e 'type == "object"' "$results" >/dev/null 2>&1; then
    echo "::warning title=rystic-action::there is no results.json to post"
    return 0
  fi
  # The token goes to curl on stdin, never in its arguments.
  tok=$(oidc_token "$RESULTS_AUDIENCE") || tok=''
  if [ -z "$tok" ]; then
    echo "::warning title=rystic-action::GitHub gave no OIDC token, so the results were not posted"
    return 0
  fi
  echo "::add-mask::$tok"
  started=$(state_get started)
  [[ $started =~ ^[0-9]+$ ]] && duration=$(($(date +%s) - started))
  # The log as the test left it, cut to a window of twice the bytes sent;
  # cut says the window starts mid-log, where a secret may start cut short.
  local window=$((2 * POST_LOG_BYTES)) cut=false
  bytes=$(state_get test_log_bytes)
  [[ $bytes =~ ^[0-9]+$ ]] || bytes=0
  if [ "$bytes" -gt "$window" ]; then
    cut=true
    { tail -c +$((bytes - window + 1)) "$STATE/test.log" 2>/dev/null | head -c "$window" || true; } >"$STATE/test-tail.log"
  else
    { head -c "$bytes" "$STATE/test.log" 2>/dev/null || true; } >"$STATE/test-tail.log"
  fi
  post_payload "$results" "$duration" false "$cut" >"$payload"
  if [ "$(wc -c <"$payload")" -gt "$POST_MAX_BYTES" ]; then
    post_payload "$results" "$duration" true "$cut" >"$payload"
  fi
  status=$(printf 'header = "Authorization: Bearer %s"\n' "$tok" |
    curl -sS --max-time 60 --retry 3 --config - -H 'Content-Type: application/json' \
      --data-binary "@$payload" -o "$answer" -w '%{http_code}' "$RESULTS_URL" 2>/dev/null) || status=000
  rm -f "$payload" "$STATE/test-tail.log"
  case $status in
    2??) note "posted the results to Shipyard: $(jq -r '.check_run_url // empty' "$answer" 2>/dev/null)" ;;
    *) echo "::warning title=rystic-action::Shipyard did not take the results (HTTP $status): $(jq -r '.error // empty' "$answer" 2>/dev/null | tr -d '\r\n' | head -c 300)" ;;
  esac
  rm -f "$answer"
}

# cmd_started: with post-results, tells the Shipyard GitHub App over the job's
# OIDC token, which it masks, that the run has started, so the App shows the
# run's Shipyard check in progress until post sends the results. It sends no
# body. Without a token it says nothing, leaving post to warn; any other
# failure is a notice, and the check then appears once the results are in.
cmd_started() {
  [ "$(input POST_RESULTS)" = true ] || return 0
  has_oidc && [ -n "$STARTED_URL" ] || return 0
  local tok status answer=$STATE/started-answer.json
  tok=$(oidc_token "$RESULTS_AUDIENCE") || tok=''
  if [ -z "$tok" ]; then
    echo "::notice title=rystic-action::GitHub gave no OIDC token, so Shipyard shows the run once its results are in"
    return 0
  fi
  echo "::add-mask::$tok"
  status=$(printf 'header = "Authorization: Bearer %s"\n' "$tok" |
    curl -sS --max-time 10 --config - --data-binary '' -o "$answer" -w '%{http_code}' "$STARTED_URL" 2>/dev/null) || status=000
  case $status in
    2??) note "Shipyard shows the run in progress: $(jq -r '.check_run_url // empty' "$answer" 2>/dev/null)" ;;
    404) echo "::notice title=rystic-action::Shipyard does not show runs in progress yet, so its check appears once the results are in" ;;
    *) echo "::notice title=rystic-action::Shipyard did not take the start of the run (HTTP $status): $(jq -r '.error // empty' "$answer" 2>/dev/null | tr -d '\r\n' | head -c 300)" ;;
  esac
  rm -f "$answer"
}

# post_payload RESULTS DURATION DROP CUT: the compact JSON post sends,
# without results.json when DROP is true. The log loses each value, and each
# non-blank line of one, as is and trimmed, of 8 or more characters held by
# an environment variable whose name says it is secret, longest first, since
# the App's copy is not masked as the job's log is. When CUT, the window's
# first characters go too, as many as the longest secret and the 3 a split
# character can add, then it keeps its last POST_LOG_BYTES characters.
post_payload() {
  local cli
  cli=$(jq -ce 'objects' "$STATE/vars/cli" 2>/dev/null) || cli=null
  jq -cn --slurpfile r "$1" --rawfile log "$STATE/test-tail.log" --argjson duration "$2" --argjson drop "$3" \
    --argjson cut "$4" --argjson keep "$POST_LOG_BYTES" --argjson cli "$cli" '
    [env | to_entries[] | select(.key | test("TOKEN|SECRET|KEY|PASSWORD|PASSWD|CREDENTIAL|LICENSE|AUTH|COOKIE|SESSION"; "i"))
      | .value | (., (split("\n")[] | (sub("^\\s+"; "") | sub("\\s+$"; "")) as $t | if $t == "" then empty else ., $t end))
      | select(length >= 8)]
      | unique | sort_by(-length) as $secrets
    | (reduce $secrets[] as $s ($log; split($s) | join("***")))
    | (if $cut then .[(($secrets[0] // "" | length) + 3):] else . end) as $clean
    | {outcome: $r[0].outcome, failing_step: $r[0].failing_step, duration_seconds: $duration,
       log_tail: (if ($clean | length) > $keep then $clean[-$keep:] else $clean end),
       results: (if $drop then null else $r[0] end)}
    + (if $cli == null then {} else {cli: $cli} end)'
}

docker_host
case ${1:-} in
  check | runs | started | disk | install | login | up | base | baseline | start | wait | test | logs | down | report | save | post | cache) "cmd_$1" ;;
  __app) as_user "$(input START)" ;;
  *) die "usage: rystic-action.sh check|runs|started|disk|install|login|up|base|baseline|start|wait|test|logs|down|report|save|post|cache" ;;
esac
