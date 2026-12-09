# rystic-action

Run your tests against [Rystic](https://www.rystic.ai) simulators on every pull request. The action starts simulators of the APIs your app calls on the runner, starts your app, runs your test command, uploads every log, and tears it all down. Point your app at the simulators, by base URL or through [interception](#calls-to-the-real-hosts), and its calls to those APIs never reach the real services.

With a Compose app, run `rystic compose up` on your machine once and commit the `rystic.yaml` it writes. Then the action needs only your key and your test command, or with [the Shipyard GitHub App](#no-secret-the-shipyard-github-app), no key at all:

```yaml
on: pull_request
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: Rystic-Inc/rystic-action@v1
        with:
          token: ${{ secrets.RYSTIC_TOKEN }}
          run: rystic compose --frozen run --rm --no-deps web npm test
```

Here `web` is the Compose service that runs your app. `rystic compose run` runs the tests in a new container of it, which gets the simulators' keys and routes. `--no-deps` leaves the running simulators as they are.

Without Compose, name the stack file and start your app on the runner:

```yaml
      - uses: Rystic-Inc/rystic-action@v1
        with:
          token: ${{ secrets.RYSTIC_TOKEN }}
          stack-file: rystic.yaml
          start: npm start
          wait-for: http://localhost:3000/health
          run: npm test
```

The job fails when the test command fails.

## What it does

1. Ends the run, passing, when [`rystic.yaml`'s `runs` key](#how-often-it-runs) leaves out what started it. Otherwise checks the inputs and the credential's shape, and masks the credential in the log. With `post-results: true`, tells [the Shipyard GitHub App](#a-check-and-a-comment-from-shipyard) the run has started, so its check shows the run in progress. On a GitHub-hosted Linux runner, with `free-disk`, starts deleting the preinstalled toolchains a stack doesn't use, in the background; the stack waits for it before it builds only while the runner has under 10 GB free.
2. Installs the `rystic` CLI at `rystic-version`. It downloads the CLI with a Compose file too, so `start` and `run` can call `rystic`.
3. With no credential set, trades the job's GitHub OIDC token for a short-lived key. Then logs Docker in to `registry.rystic.ai` with the credential.
4. Starts the stack, one of three ways:
   - With neither `stack-file` nor `compose-file`, it runs `rystic compose --frozen up -d --build` in `working-directory`, which must hold a `rystic.yaml`. That starts your own Compose files beside the simulators `rystic.yaml` lists, and waits for them to turn healthy. `--frozen` never changes `rystic.yaml`. When your app's packages or environment variable names show it uses a service whose simulator the file lacks, the step warns, names it and starts without it: the gateway refuses every call to that service's hosts, so none reaches the real service, and `.rystic/results.json` lists the simulator under `missing_simulators`. With [the Shipyard GitHub App](#no-secret-the-shipyard-github-app) installed, the App opens a pull request that adds it to `rystic.yaml`. When nothing in the stack can refuse those calls, such as a stack with no gateway or a gateway with `egress: open`, the step fails instead and names the simulator.
   - A `stack-file` with `rystic up`.
   - A `compose-file` with `docker compose up --wait --build`.

   Both Compose ways rebuild your `build:` images every run, so changes to your code are always built in. Teardown removes the images it built under the run's own project names. On a GitHub-hosted runner, `rystic compose` builds each app wired to the simulators with [GitHub's cache](https://docs.docker.com/build/cache/backends/gha/), so a build whose inputs are unchanged reuses the layers an earlier run on the branch or the default branch built. The stack starts without waiting to save the cache: the action saves it as its last step. A self-hosted runner builds with no cache.
5. On a pull request, fetches the base commit (`git fetch --no-tags --depth=1 origin <base sha>`), which `actions/checkout`'s default depth leaves out, so `rystic compose scenarios` can tell whether the pull request changes your app. It is best effort: a fetch that fails is a notice in the log and never fails the run, and a push runs no fetch.
   Then, with `rystic compose`, it looks up [the base commit's earlier scenario results](#scenarios-compared-with-the-base-commit) and writes them to `.rystic/baseline.json` for `rystic compose scenarios` to compare with.
6. Starts your app with `start` in the background, then waits for `wait-for` to answer.
7. Runs `run`. Its exit status is the step's. With `scenarios: true`, it then runs [your scenarios](#your-scenarios) in `rystic/scenarios/`, once that folder holds one.
8. Always: writes the logs and uploads them as an artifact, stops your app, tears the stack down, then writes [the results](#the-results) and uploads them as a second artifact, whether the tests passed, failed or were cancelled. With `rystic compose`, teardown prints the gap report: each vendor host the stack refused, with the simulator to add, and each call a simulator doesn't support yet.
   On a push, or a pull request from the repository itself, it keeps the run's scenario results as [the baseline](#scenarios-compared-with-the-base-commit) for later pull requests.
9. With `post-results: true`, sends the results to [the Shipyard GitHub App](#a-check-and-a-comment-from-shipyard), which completes its check and posts a pull request comment.
10. On a GitHub-hosted runner with `rystic compose`, once the stack started, saves the build cache for the next run, unless the run was cancelled. It builds again from the layers the runner already holds, so it mostly uploads them to GitHub's cache. It first builds once more without saving: when a file `start` or `run` wrote changed what your images build from, it saves nothing, so no such file reaches the cache. List such files, and `.rystic`, in `.dockerignore`. A failed save is a warning, never a failed run.

## The credential

Give the action one of these, from a repository secret, or neither and [use the Shipyard GitHub App](#no-secret-the-shipyard-github-app):

- **`token`**, an API key, on Free and Pro. Create a **Team (for CI)** key at [Account → API keys](https://www.rystic.ai/account/api-keys), so CI keeps working when a person leaves, then `gh secret set RYSTIC_TOKEN` and paste it at the prompt. The simulators check in with Rystic while they run, so the runner needs outbound HTTPS to `lease.rystic.ai`.
- **`license`**, a license file, on Enterprise: `gh secret set RYSTIC_LICENSE < rystic-license.json`. JSON or base64 both work.

With neither input set, the action reads the `RYSTIC_TOKEN` or `RYSTIC_LICENSE` environment variable instead, such as one a job's `env:` sets. Either input, or either variable, always wins over the Shipyard GitHub App.

The action logs Docker in with the user `token` or `license` to match, and gives the stack `RYSTIC_TOKEN` or `RYSTIC_LICENSE`, never both. Neither is in the environment of your `start` and `run` commands, and the action removes its registry login when it finishes.

### No secret: the Shipyard GitHub App

With neither a license nor a key set, the action asks GitHub for the job's OIDC token, which proves the repository and run it comes from, and trades it at rystic.ai for a key that lasts 6 hours. The key is masked in the log and used only for the run. Set it up once:

1. Install [the Shipyard GitHub App](https://github.com/apps/shipyard-apps/installations/new) on the repository.
2. Link the installation to your Rystic organization at [rystic.ai/github/connect](https://www.rystic.ai/github/connect), so its runs use your plan. An organization admin links it.
3. Grant the job the permission to request the token:

```yaml
permissions:
  contents: read
  id-token: write
```

Then leave `token` and `license` out:

```yaml
      - uses: Rystic-Inc/rystic-action@v1
        with:
          run: rystic compose --frozen run --rm --no-deps web npm test
```

GitHub gives no OIDC token to a pull request from a fork, and rystic.ai refuses runs started by `pull_request_target` or `workflow_run`, so neither gets a key this way.

## Inputs

| Input | Required | Default | What it does |
|---|---|---|---|
| `token` | no | | Your Rystic API key (`rys_…`). Pass it from a secret. Set this or `license`, or neither to [use the Shipyard GitHub App](#no-secret-the-shipyard-github-app). |
| `license` | no | | Your Rystic license: the license file's JSON, or its base64. Pass it from a secret. Set this or `token`, or neither to [use the Shipyard GitHub App](#no-secret-the-shipyard-github-app). |
| `rystic-version` | no | `latest` | The `rystic` CLI to install: a version such as `0.0.97`, or `latest`. `rystic compose` needs 0.0.45 or newer, and `rystic compose --frozen run` in `run` needs 0.0.46. |
| `stack-file` | no | | A `rystic.yaml` to start with `rystic up`. Its simulators run on the runner, at the ports the file names. With neither this nor `compose-file`, the action runs `rystic compose` with the `rystic.yaml` in `working-directory`. |
| `compose-file` | no | | A Compose file to start with `docker compose up --wait --build`, such as one `rystic export compose` wrote. The action sets `RYSTIC_TOKEN` or `RYSTIC_LICENSE` for the file to pass on; with a `token`, give each simulator `RYSTIC_TOKEN: ${RYSTIC_TOKEN}`. Set this or `stack-file`, not both. |
| `start` | no | | A command that starts your app. It runs in the background once the stack is up; its output goes to `app.log` in the logs. A command that exits 0 at once, such as `docker run -d`, is fine; one that exits non-zero before `wait-for` answers fails the step. |
| `wait-for` | no | | A URL the action waits for before the tests run, such as your app's health check. It must answer with a status below 400. |
| `wait-timeout` | no | `300` | Seconds to wait for the stack to come up, and again for `wait-for`. |
| `run` | yes | | The command that runs your tests. It runs as a step's `run` does, in `bash -eo pipefail`, so any failing line fails it. With `scenarios: true` it may be empty, so that only [your scenarios](#your-scenarios) run. |
| `strict` | no | `false` | With a `stack-file` whose services set `intercept: true`, refuse every host no simulator covers, so a call your app makes to any other service fails instead of reaching it. With `rystic compose`, set `gateway: {strict: true}` in `rystic.yaml` instead. |
| `working-directory` | no | `.` | The directory the files are relative to and the commands run in. |
| `free-disk` | no | `true` | On a GitHub-hosted Linux runner, delete what the image preinstalls that a stack doesn't use before the stack builds: the Android SDK, .NET, Haskell, CodeQL and the hosted tool cache, keeping any toolchain a setup action put on `PATH` or in the environment, or that `start` or `run` names. That frees about 20–30 GB of the runner's 14 GB free, which a large app's images and the simulators' can fill. The deletion runs in the background, and the stack waits for it before it builds only while the runner has under 10 GB free. The log shows the free disk before and after. Self-hosted runners, custom images and container jobs are left as they are. Set `false` if a later step uses one of the image's own toolchains, such as its .NET, without a setup action. |
| `scenarios` | no | `false` | With `rystic compose`, run [your scenarios](#your-scenarios) after `run`: each folder in `rystic/scenarios/` beside `rystic.yaml`, through `rystic compose scenarios`, which takes `run`'s exit as your tests' result. No other folder runs. While `rystic/scenarios/` holds no scenario, none runs and `run`'s exit is the step's. Needs `rystic-version` 0.0.64 or newer. Leave it `false` when `run` calls `rystic compose scenarios` itself. |
| `post-results` | no | `false` | Tell the Shipyard GitHub App when the run starts, then send it the outcome, the failing step, the end of the test output and the results. The App shows a `Shipyard` check in progress from the start, completes it with the results and posts a pull request comment. Needs the App installed on the repository and `permissions: id-token: write`. See [A check and a comment from Shipyard](#a-check-and-a-comment-from-shipyard). |
| `github-token` | no | `${{ github.token }}` | The token that finds [the base commit's earlier scenario results](#scenarios-compared-with-the-base-commit) on a pull request. The job's own token needs `permissions: actions: read`. |
| `logs-name` | no | `rystic-logs-<job>-<random>` | The name of the logs artifact; the results artifact adds `-results`. The default is new each time, so a matrix's legs never collide; a name you set, and that name with `-results`, must be unique in the run. |

`start` and `run` get the step's own `env:`, the `rystic` CLI on `PATH`, and `RYSTIC_HOME` pointing at the stack, so `rystic ps`, `rystic reset` and `rystic logs` work in them. With a `compose-file`, they also get `COMPOSE_PROJECT_NAME` and `COMPOSE_FILE`, so `docker compose exec` reaches the stack. With `rystic compose`, they get `COMPOSE_PROJECT_NAME`, so `rystic compose exec` and `rystic compose reset` reach the stack.

## Outputs

| Output | What it holds |
|---|---|
| `outcome` | `passed`, `failed` or `cancelled`, or `skipped` when [`runs`](#how-often-it-runs) left the run out. Empty when the action refused its inputs. |
| `failing-step` | The first step that did not succeed: `install`, `login`, `up` (the stack), `start` (your app) or `run` (your tests). Empty when the run passed. |
| `results` | The path of the run's `results.json` on the runner. |

The action fails when the tests fail, so a later step that reads these needs `if: always()`. A later use of the action in the same job replaces `results.json`; copy it first to keep it.

## The results

After teardown the action writes `results.json`, uploads it as the artifact `<logs name>-results` (such as `rystic-logs-test-1a2b3c4d-results`), kept 7 days, and adds a summary to the job's page. The summary is what `rystic compose summary` prints for `results.json`, the same text the Shipyard check shows, less the end of the test log, which the job's own log holds. A test's error is shown only when the event says the repository is private or internal. With no `rystic` CLI, one too old to print it, or when it fails, the summary shows the outcome and the step that failed. The file looks like this:

```json
{
  "schema": 1,
  "simulators": [
    {"name": "pay", "product": "stripe-twin", "requests": 12, "errors": 0, "unmatched": 1,
     "unsupported": [{"method": "POST", "route": "/v1/terminal/readers", "requests": 2}]}
  ],
  "gateway": {
    "tallied": true,
    "started_at": "2026-11-12T17:00:00Z",
    "refused_hosts": [
      {"host": "api.resend.com", "requests": 3, "simulated_by": ["resend-twin"], "add": ["resend"]}
    ],
    "truncated": false
  },
  "outcome": "failed",
  "failing_step": "run"
}
```

- `simulators` and `gateway` are what `rystic compose down` counted through the stack's gateway: each simulator's calls, server errors (`errors`), calls no operation matched (`unmatched`) and calls it doesn't support yet (`unsupported`), and each vendor host the gateway refused, with the `rystic compose add` names of the simulators to add. With `rystic compose`, the action also adds `outcome` and `failing_step` to the `.rystic/results.json` that teardown wrote.
- `timings` is each step's seconds: the CLI's `up_seconds`, `up_images_seconds`, `up_wait_seconds` and `scenarios_seconds`, which a newer CLI writes, and the action's own `install_seconds`.
- With a `stack-file` or a `compose-file`, or when the gateway kept no count, `simulators` is empty and `gateway.tallied` is `false`: no count was made, which is not a count of zero.
- With `rystic compose scenarios`, `app_tests` holds your app's own test result and `scenarios.results` each scenario's. The job summary then shows both results, and names each failing scenario with what the simulator run found: a Rystic issue, flaky or failed.
- A reader ignores keys it does not know, and refuses another `schema`.

## Scenarios compared with the base commit

A scenario that fails on a pull request may have failed before the change too. To tell the two apart, `rystic compose scenarios` compares each failing scenario with the same scenario's result on the pull request's base commit.

- **Keeping results.** After a push, or a pull request from the repository itself, with `rystic compose scenarios` in `run`, the action uploads the run's `results.json` as the artifact `rystic-baseline-<tree>-<dir>`, kept 90 days. `<tree>` is the tested commit's tree hash (`git rev-parse HEAD^{tree}`), and `<dir>` is the first 12 hex digits of the SHA-256 of `working-directory`'s path in the repository (`.` for the root), so two apps in one repository each keep their own. A pull request's run tests the merge of its branch into the base branch, so a squash merge of the pull request finds that run's results. A pull request from a fork keeps nothing.
- **Finding them.** On a pull request, before the tests run, the action asks GitHub for the newest unexpired `rystic-baseline-<tree>-<dir>` of the base commit's tree and the same `working-directory`, from this repository's own runs only, never a fork's. It writes `.rystic/baseline.json` beside `.rystic/results.json`: the results it found, with the commit, event and run they came from, or why there are none:

  | Cause | What it means |
  |---|---|
  | `no_permission` | The workflow cannot read the repository's runs. Add `actions: read` to its `permissions`. |
  | `expired` | The base commit's results passed their 90 days. |
  | `no_run` | No run of this repository kept results for the base commit's tree, or they could not be read. |
  | `not_fetched` | The base commit was not fetched, so its tree is unknown. |

  Without a baseline, a failing scenario shows as inconclusive, never as broken by the change. The lookup never fails the run; each case is a notice in the log.

The lookup uses the job's own token, which needs this permission:

```yaml
permissions:
  contents: read
  actions: read
```

## Your scenarios

`rystic compose scenarios` runs each folder in `rystic/scenarios/` beside `rystic.yaml`, and no other folder. When Shipyard verifies your app's changes each day, it commits each day's verification under `rystic/verifications/<date>/`: a report, the scenarios it wrote for that day's changes in `scenarios/`, and each bug it reproduced in `bugs/`, as a scenario that fails until the bug is fixed. CI never runs a folder there, so merging a day's verification leaves your CI as it was.

With `scenarios: true`, the action runs `rystic compose scenarios` after `run` itself, so nothing in the workflow changes when your first scenario arrives:

- While `rystic/scenarios/` holds no scenario, no scenario runs, a notice in the log says so, and the step's exit is `run`'s.
- Once it holds one, every run the workflow starts runs all of `rystic/scenarios/` after `run`, scheduled runs included. `run`'s exit goes to `rystic compose scenarios --app-exit`, so [the results](#the-results) and the job summary show both, and the step fails when either does.
- With an empty `run`, only the scenarios run, and the results hold no result for your app's own tests.
- When `run` already calls `rystic compose scenarios`, the action runs none of its own.

To run a scenario from a day's verification in CI, move its folder into `rystic/scenarios/` in a pull request. `git mv` needs the folder to exist, which it does not before your first scenario:

```sh
mkdir -p rystic/scenarios
git mv rystic/verifications/2026-12-09/scenarios/signup rystic/scenarios/signup
```

Keep its name unless another scenario there has it: `git mv` puts a folder inside one of the same name, so to replace a scenario, `git rm -r` it first. When its `scenario.yaml` names another scenario under `seed_from` or `after`, move that one too, since those names are read in `rystic/scenarios/`. A bug's folder fails until the bug is fixed: move it with the fix, so CI keeps the bug fixed.

The pull request's run runs the moved scenario and shows its result. That run fails when a scenario does not load, such as one whose `seed_from` names a scenario left behind, but not when one runs and fails: a pull request that changes only files under `rystic/` cannot have broken your app. So check that the moved scenario passed in that run before you merge. From then on, runs on your default branch and scheduled runs fail when it fails.

## How often it runs

A top-level `runs` key in `rystic.yaml` (the `stack-file`, when you set one) chooses which runs go ahead. With a `compose-file`, every run goes ahead.

| `runs` | Runs on |
|---|---|
| `every_pr`, or no key | `pull_request`, `pull_request_target` and `push` |
| `every_6_hours` | each `schedule` tick |
| `nightly` | the one `schedule` tick a day set from 06:00 to 11:59 UTC |

Any other trigger, such as `workflow_dispatch`, always runs. A run `runs` leaves out ends at the action's first step: it passes in seconds, asks for no credential, installs nothing, tells Shipyard nothing, and says in its log and job summary which setting skipped it. Its `outcome` is `skipped`. A value other than these three fails the run and names them.

For `every_6_hours` and `nightly`, the workflow needs a schedule whose ticks are 6 hours apart, beside its other triggers:

```yaml
on:
  pull_request:
  push:
    branches: [main]
  schedule:
    - cron: '17 */6 * * *'
```

Any schedule with ticks 6 hours apart sets one tick a day from 06:00 to 11:59 UTC. `nightly` reads the tick's time from the cron that started the run, so a run GitHub starts late still counts as its own tick. Write `runs:` and its value on one line.

The steps before the action still run on a trigger `runs` leaves out. To skip them too, such as a toolchain setup or a build, add `Rystic-Inc/rystic-action/check@v1` after the checkout and gate them on its `skip` output. It reads the same `runs` key the action does, asks for no credential and installs nothing. Give it the action's `working-directory`, and its `stack-file` or `compose-file` when you set one:

```yaml
    steps:
      - uses: actions/checkout@v4
      - id: rystic-runs
        uses: Rystic-Inc/rystic-action/check@v1
      - uses: actions/setup-node@v6
        if: steps.rystic-runs.outputs.skip != 'true'
        with:
          node-version: 22
      - uses: Rystic-Inc/rystic-action@v1
        with:
          run: npm test
```

`skip` is `true` when the action will skip the run and `false` otherwise. Leave the action's own step ungated: on a skipped run it says why in the log and job summary, and its `outcome` is `skipped`.

## A check and a comment from Shipyard

With the Shipyard GitHub App installed on the repository, `post-results: true` has the action tell the App when each run starts and send it the run's results at the end. The App shows a check named `Shipyard` on the commit, in progress from the run's start, and keeps one comment on the pull request, updated on each run. When the start cannot be sent, the log has a notice and the check appears once the results are in. The finished check shows whether the run passed, the step that failed, the end of the test output when the run did not pass, and the services your app reached that no simulator answered. The comment shows the steps and links to the check.

The action proves which repository and run it comes from with the job's GitHub OIDC token, so the workflow needs no extra secret, only this permission:

```yaml
permissions:
  contents: read
  id-token: write
```

It sends the outcome, the failing step, the run's length, up to the last 65,536 characters of the test command's output and `results.json` (left out when the upload would pass 1 MB). The test command's output then also goes to a file, with stderr joined to stdout. A post that fails is a warning in the log and never fails the job. Pull requests from forks get no OIDC token, and runs started by `pull_request_target` or `workflow_run` are refused, so neither gets a check.

GitHub masks secrets in the job's log, but not in the copy the action sends. Before sending, the action replaces with `***` its own credential: the key or license you gave it, in each form it masks in the log, or the key it got for the run. It also replaces each value of 8 or more characters, and each non-blank line of one, as printed or trimmed, of 8 or more characters, held by an environment variable whose name has `TOKEN`, `SECRET`, `KEY`, `PASSWORD`, `PASSWD`, `CREDENTIAL`, `LICENSE`, `AUTH`, `COOKIE` or `SESSION` in it. A secret under another name stays as printed, so the check shows the end of the test output only for private and internal repositories. On a public repository it links to the job's log instead.

Every job of a run that posts updates the same check, and the check keeps the worst outcome among them, so a passing matrix leg never hides a failing one. Two workflows that both post on one commit each get a `Shipyard` check, and GitHub shows the later one.

## Calls to the real hosts

A stack file whose services set `intercept: true` routes your app's calls to the vendors' own hosts, such as `api.stripe.com`, to the simulators, with no change to your app's base URLs. The action then runs `start` and `run` through `rystic exec`, which sets the proxy and certificate variables. `strict: true`, or `gateway: {strict: true}` in the stack file, refuses every other host. Without it, calls to hosts no simulator covers go out as usual, and so does every call with a `compose-file`, whose own `rystic-gateway` service only routes apps inside Compose. This needs `rystic-version` 0.0.41 or newer; older versions of `rystic up` refuse the `intercept` key.

With `rystic compose`, your Compose services reach the vendors' hosts through the stack's gateway, which routes each host a simulator in `rystic.yaml` covers to that simulator and refuses the hosts of the vendors Rystic simulates that `rystic.yaml` lacks; teardown names each in the gap report. Their network has no other route out unless `rystic.yaml` sets `gateway: {egress: open}`: a call through the proxy to any other host goes out under the gateway's policy, and one that ignores the proxy fails.

## Troubleshooting

**Where the logs are.** Every run uploads an artifact named `rystic-logs-<job>-<random>` (or `logs-name`), kept 7 days. A failed upload shows as an error and doesn't fail the job. Download it from the run's summary page. It holds:

- `app.log`: your app's output.
- `rystic/*.log`: each simulator's log, and `rystic/gateway/*.log` for the gateway's, with a stack file.
- `rystic-ps.txt`: the simulators that were running, with a stack file.
- `compose.log`: `docker compose ps` and every service's log, with a Compose file or `rystic compose`.
- `scenario-logs/<scenario>/<service>.log`: each failed scenario's service logs from when it began, with `rystic compose`.

[The results](#the-results) are an artifact of their own, `<logs name>-results`, uploaded after the teardown.

The logs may name your license's holder and expiry date, never the license or the key. On a public repository, anyone who can see the run can download them.

**Pull requests from forks.** GitHub gives a pull request from a fork no secrets and no OIDC token, and Dependabot's pull requests none of your Actions secrets, so the action fails at its first step: `neither license nor token is set`. Skip the step for them:

```yaml
      - uses: Rystic-Inc/rystic-action@v1
        if: github.actor != 'dependabot[bot]' && (github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository)
```

**`the exchange at https://www.rystic.ai/api/github/exchange refused the job's OIDC token`.** The rest of the line is rystic.ai's reason. `not_linked` means the Shipyard installation is not linked to a Rystic organization yet: link it at the URL the line ends with. `repo_not_installed` means the installation does not cover this repository: add the repository to it in GitHub's settings, under **Settings → Applications** for your account or **Settings → GitHub Apps** for an organization. `plan` means your plan does not cover CI runs. `installation_gone` or `installation_suspended` means the App was removed from the repository or suspended. `event_refused` means the run was started by `pull_request_target` or `workflow_run`. A run that was rate limited already asked again before failing.

**`the exchange at https://www.rystic.ai/api/github/exchange failed (HTTP 5xx)`**, or **`could not reach`** it. rystic.ai was unavailable. After a 502, 503, 504 or no answer, the action already asked again twice before failing. Run the job again, or set a `token` to run without the exchange.

**`docker login to registry.rystic.ai refused the token`** (or `the license`). The key was revoked, or the license expired or was replaced. Store a current one in the secret.

**A simulator container exits at once, asking for a license or a key.** One image tag holds two builds: the registry serves the one for the credential that pulled it, a license's or an API key's. A runner that pulled the tag with the other credential keeps that build, so remove it (`docker image rm registry.rystic.ai/<product>:<version>`) or keep each runner on one credential. GitHub's hosted runners start empty, so this only happens on your own runners.

**`rystic up exited ...`.** The message after it is the CLI's own, naming the stack file's problem. `rystic up -f rystic.yaml` reproduces it on your machine.

**`rystic compose up exited ...`.** The CLI's own message is in the lines above it. When it says a simulator is detected but not in `rystic.yaml` and the stack cannot refuse every call to it, your app now uses a service the file doesn't list, and nothing in the stack can keep its calls from the real service: run `rystic compose up` on your machine and commit `rystic.yaml`. A missing simulator the stack can refuse fails nothing: the step warns and the run goes on without it. `rystic compose --frozen up` reproduces the step.

**`no rystic.yaml in ...`.** With neither `stack-file` nor `compose-file`, the action runs `rystic compose` and needs a `rystic.yaml` in `working-directory`. Run `rystic compose up` on your machine and commit the file it writes, or set `working-directory` to the directory that holds it.

**`wait-for: ... did not answer`, or `the app exited`.** The step prints the last 50 lines of your app's output. A common cause is an app listening on a different port than `wait-for` names.

**Runners.** The action runs on Linux and macOS runners. `rystic compose`, a `compose-file`, or a stack file service with `runner: docker`, needs Docker, which GitHub's Linux runners have and its macOS runners don't. Two jobs on one self-hosted machine share its ports, so give each stack its own. Runners that share one Docker daemon share its host ports too: with a Compose file that publishes fixed host ports, put your own lock around the job, so two runs never hold the ports at once. The same goes for a `build:` service that names a fixed `image:` tag, which two runs would both build and tag; without `image:`, each run's build gets its own name.

## License

MIT
