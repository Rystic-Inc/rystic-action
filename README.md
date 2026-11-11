# rystic-action

Run your tests against [Rystic](https://www.rystic.ai) simulators on every pull request. The action starts simulators of the APIs your app calls on the runner, starts your app, runs your test command, uploads every log, and tears it all down. Point your app at the simulators, by base URL or through [interception](#calls-to-the-real-hosts), and its calls to those APIs never reach the real services.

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
          stack-file: rystic.yaml
          start: npm start
          wait-for: http://localhost:3000/health
          run: npm test
```

The job fails when the test command fails.

## What it does

1. Checks the inputs and the credential's shape, and masks the credential in the log.
2. Installs the `rystic` CLI at `rystic-version`. It downloads the CLI with a Compose file too, so `start` and `run` can call `rystic`.
3. Logs Docker in to `registry.rystic.ai` with the credential.
4. Starts the stack: a `rystic.yaml` with `rystic up`, or a Compose file with `docker compose up --wait --build`, which rebuilds the file's `build:` images every run, so changes to your code are always built in. Teardown removes the images it built under the run's own project names.
5. Starts your app with `start` in the background, then waits for `wait-for` to answer.
6. Runs `run`. Its exit status is the step's.
7. Always: writes the logs, uploads them as an artifact, stops your app and tears the stack down, whether the tests passed, failed or were cancelled.

## The credential

Give the action one of these, from a repository secret:

- **`token`**, an API key, on Free and Pro. Create a **Team (for CI)** key at [Account → API keys](https://www.rystic.ai/account/api-keys), so CI keeps working when a person leaves, then `gh secret set RYSTIC_TOKEN` and paste it at the prompt. The simulators check in with Rystic while they run, so the runner needs outbound HTTPS to `lease.rystic.ai`.
- **`license`**, a license file, on Enterprise: `gh secret set RYSTIC_LICENSE < rystic-license.json`. JSON or base64 both work.

The action logs Docker in with the user `token` or `license` to match, and gives the stack `RYSTIC_TOKEN` or `RYSTIC_LICENSE`, never both. Neither is in the environment of your `start` and `run` commands, and the action removes its registry login when it finishes.

## Inputs

| Input | Required | Default | What it does |
|---|---|---|---|
| `token` | one of the two | | Your Rystic API key (`rys_…`). Pass it from a secret. |
| `license` | one of the two | | Your Rystic license: the license file's JSON, or its base64. Pass it from a secret. |
| `rystic-version` | no | `0.0.41` | The `rystic` CLI to install: a version such as `0.0.41`, or `latest`. |
| `stack-file` | one of the two | | A `rystic.yaml` to start with `rystic up`. Its simulators run on the runner, at the ports the file names. |
| `compose-file` | one of the two | | A Compose file to start with `docker compose up --wait --build`, such as one `rystic export compose` wrote. The action sets `RYSTIC_TOKEN` or `RYSTIC_LICENSE` for the file to pass on; with a `token`, give each simulator `RYSTIC_TOKEN: ${RYSTIC_TOKEN}`. |
| `start` | no | | A command that starts your app. It runs in the background once the stack is up; its output goes to `app.log` in the logs. A command that exits 0 at once, such as `docker run -d`, is fine; one that exits non-zero before `wait-for` answers fails the step. |
| `wait-for` | no | | A URL the action waits for before the tests run, such as your app's health check. It must answer with a status below 400. |
| `wait-timeout` | no | `180` | Seconds to wait for the stack to come up, and again for `wait-for`. |
| `run` | yes | | The command that runs your tests. It runs as a step's `run` does, in `bash -eo pipefail`, so any failing line fails it. |
| `strict` | no | `false` | With a `stack-file` whose services set `intercept: true`, refuse every host no simulator covers, so a call your app makes to any other service fails instead of reaching it. |
| `working-directory` | no | `.` | The directory the files are relative to and the commands run in. |
| `logs-name` | no | `rystic-logs-<job>-<random>` | The name of the logs artifact. The default is new each time, so a matrix's legs never collide; a name you set must be unique in the run. |

`start` and `run` get the step's own `env:`, the `rystic` CLI on `PATH`, and `RYSTIC_HOME` pointing at the stack, so `rystic ps`, `rystic reset` and `rystic logs` work in them. With a `compose-file`, they also get `COMPOSE_PROJECT_NAME` and `COMPOSE_FILE`, so `docker compose exec` reaches the stack.

## Calls to the real hosts

A stack file whose services set `intercept: true` routes your app's calls to the vendors' own hosts, such as `api.stripe.com`, to the simulators, with no change to your app's base URLs. The action then runs `start` and `run` through `rystic exec`, which sets the proxy and certificate variables. `strict: true`, or `gateway: {strict: true}` in the stack file, refuses every other host. Without it, calls to hosts no simulator covers go out as usual, and so does every call with a `compose-file`, whose own `rystic-gateway` service only routes apps inside Compose. This needs `rystic-version` 0.0.41 or newer; older versions of `rystic up` refuse the `intercept` key.

## Troubleshooting

**Where the logs are.** Every run uploads an artifact named `rystic-logs-<job>-<random>` (or `logs-name`), kept 7 days. A failed upload shows as an error and doesn't fail the job. Download it from the run's summary page. It holds:

- `app.log`: your app's output.
- `rystic/*.log`: each simulator's log, and `rystic/gateway/*.log` for the gateway's, with a stack file.
- `rystic-ps.txt`: the simulators that were running, with a stack file.
- `compose.log`: `docker compose ps` and every service's log, with a Compose file.

The logs may name your license's holder and expiry date, never the license or the key. On a public repository, anyone who can see the run can download them.

**Pull requests from forks.** GitHub gives a pull request from a fork no secrets, and Dependabot's pull requests none of your Actions secrets, so the action fails at its first step: `neither license nor token is set`. Skip the step for them:

```yaml
      - uses: Rystic-Inc/rystic-action@v1
        if: github.actor != 'dependabot[bot]' && (github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository)
```

**`docker login to registry.rystic.ai refused the token`** (or `the license`). The key was revoked, or the license expired or was replaced. Store a current one in the secret.

**A simulator container exits at once, asking for a license or a key.** One image tag holds two builds: the registry serves the one for the credential that pulled it, a license's or an API key's. A runner that pulled the tag with the other credential keeps that build, so remove it (`docker image rm registry.rystic.ai/<product>:<version>`) or keep each runner on one credential. GitHub's hosted runners start empty, so this only happens on your own runners.

**`rystic up exited ...`.** The message after it is the CLI's own, naming the stack file's problem. `rystic up -f rystic.yaml` reproduces it on your machine.

**`wait-for: ... did not answer`, or `the app exited`.** The step prints the last 50 lines of your app's output. A common cause is an app listening on a different port than `wait-for` names.

**Runners.** The action runs on Linux and macOS runners. A `compose-file`, or a stack file service with `runner: docker`, needs Docker, which GitHub's Linux runners have and its macOS runners don't. Two jobs on one self-hosted machine share its ports, so give each stack its own. Runners that share one Docker daemon share its host ports too: with a Compose file that publishes fixed host ports, put your own lock around the job, so two runs never hold the ports at once. The same goes for a `build:` service that names a fixed `image:` tag, which two runs would both build and tag; without `image:`, each run's build gets its own name.

## License

MIT
