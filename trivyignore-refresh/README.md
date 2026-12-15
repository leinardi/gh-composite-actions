# trivyignore-refresh

Keeps a Trivy ignore file's exceptions from lapsing unseen. Each entry of `.trivyignore.yaml`
carries an `expired_at` that Trivy enforces: from that date the finding fails the gate again. Run
weekly beside the scheduled scan, this action first checks the expiries; once an entry is **due**
(it expires within `window-days` days, or already has), it scans every image the gate scans with
the latest Trivy, **without** the ignore file, and rewrites the file:

- an entry whose vulnerability no image carries any more is **dropped**;
- an entry still found keeps only the **paths** it was found in;
- a due entry still found gets `expired_at` today plus `extend-days` days.

It never adds an entry: a finding no entry covers is only listed in the pull request, for a
person to fix or except. Then it opens a pull request on `branch` with the file and an account of
each change (or updates the one already open), and the run passes: the pull request is the
reminder, reviewed and merged like any other. With nothing due it does nothing, not even install
Trivy.

The file is edited as text, so comments, anchors and layout survive. When a dropped entry defines
an anchor others use (`statement: &why`, `paths: &shared`), the anchor moves to the first entry
left that uses it. Paths shared through an anchor are never trimmed. Only the YAML that Trivy
ignore files use is read; anything else (flow collections, nested lists, tags) fails the step with
nothing changed. Matching stays on the safe side: a path matches as a glob against a finding's
target and package path, an id also through its vendor ids, and an entry whose id is found but at
none of its paths is kept whole. A due entry outside `vulnerabilities` (a secret, a licence, a
misconfiguration) fails the step, since no image scan can verify it.

The scan is trivy-gate's, less the exceptions: `--config ""`, `--ignorefile ""`, `--scanners
vuln`, the same `severity` and `ignore-unfixed`, and no `TRIVY_*` variable but the registry
credentials.

## The pull request

The branch belongs to the action: each run resets it to the checked-out commit and commits the
refreshed file through the contents API, so the commit is the token's identity. An open pull
request that already proposes the same file is left as it is (`up-to-date`); one carrying a commit
whose first line is not `commit-message` (someone pushed a fix to it) is never touched
(`left-alone`, with a warning).

A pull request opened with the workflow's `GITHUB_TOKEN` starts no `pull_request` workflow, so a
required check never reports on it. Pass a GitHub App installation token
(`actions/create-github-app-token`) with `contents: write` and `pull-requests: write` instead.

## Inputs

| Name | Required | Default | Description |
| --- | --- | --- | --- |
| `github-token` | no | `""` | The token that pushes the branch and opens the pull request; not needed with `dry-run`. |
| `images` | yes |  | One `reference [platform]` per line, best by digest: every image the gate scans, since an entry no listed image needs is dropped. |
| `ignorefile` | no | `.trivyignore.yaml` | The ignore file, in a checkout of the base branch. |
| `window-days` | no | `10` | An entry expiring within this many days, or expired, is due. Longer than the time between runs. |
| `extend-days` | no | `30` | A due entry still needed expires this many days from today. At least `window-days` plus 7. |
| `severity` | no | `HIGH,CRITICAL` | As trivy-gate's. |
| `ignore-unfixed` | no | `true` | As trivy-gate's. |
| `trivy-version` | no | `latest` | As trivy-gate's. |
| `branch` | no | `trivyignore-refresh` | The pull request's branch, reset on each run. |
| `base-branch` | no | `""` | The pull request's base. Empty: the default branch. |
| `commit-message` | no | `chore(trivy): refresh the expiring Trivy exceptions` | The commit message; its first line is the title. |
| `dry-run` | no | `false` | `true`: print the refreshed file and the account, open nothing. |

## Outputs

| Name | Description |
| --- | --- |
| `due` | How many entries were due. |
| `result` | `none`, `dry-run`, `opened`, `updated`, `up-to-date` or `left-alone`. |
| `pr-number` | The pull request's number, when there is one. |

## Permissions

None of the job's own beyond `contents: read` for the checkout and setup-trivy. The
`github-token` needs `contents: write` and `pull-requests: write`. A private image needs a registry
login in an earlier step. `jq`, `python3` and `git` must be on the runner (they are on every
GitHub-hosted one).

## Usage

```yaml
permissions:
  contents: read

jobs:
  ignorefile:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@<sha> # v7.0.1
        with:
          persist-credentials: false

      - id: token
        uses: actions/create-github-app-token@<sha> # v3.4.0
        with:
          client-id: ${{ vars.TRIVYIGNORE_APP_CLIENT_ID }}
          private-key: ${{ secrets.TRIVYIGNORE_APP_PRIVATE_KEY }}
          permission-contents: write
          permission-pull-requests: write

      - uses: leinardi/gh-composite-actions/trivyignore-refresh@<sha> # v1.5.0
        with:
          github-token: ${{ steps.token.outputs.token }}
          images: |
            ghcr.io/acme/app@sha256:... linux/amd64
          commit-message: "ci(release): refresh the expiring Trivy exceptions"
```
