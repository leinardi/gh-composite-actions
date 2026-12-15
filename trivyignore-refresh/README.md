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

The file is edited as text, so comments, anchors and layout survive. When a dropped entry defines an
anchor others use (`statement: &why`, `paths: &shared`), the anchor moves to the first entry left
that uses it. Paths shared through an anchor are never trimmed. Only the YAML that Trivy ignore
files use is read; anything else (flow collections, nested lists, tags, escapes in double-quoted
scalars, an `expired_at` that is not a one-line date, a due `expired_at` whose anchor other fields
use) fails the step with nothing changed. A glob with alternatives nested more than eight deep, or
expanding to more than 64 alternatives, is refused too. Matching stays on the safe side: a literal
path matches a finding's target or package path exactly, a glob matches as Trivy's doublestar
patterns do and is never trimmed, an entry with both `paths` and `purls` covers a finding only when
both match (a purl without a version matches every version of its package, as in Trivy, but its
subpath must be the same; percent escapes are decoded, so `pkg:npm/@babel/core` matches
`pkg:npm/%40babel/core@7.0.0`; both must be lists when present; an empty list, like an absent one,
matches everything, as in Trivy; deciding which entries to keep, package names compare without case,
and for pypi with `_` and `-` alike, which can only keep an entry, while the list of uncovered
findings compares them exactly, so it never hides one; a qualifier given twice in an entry's purl
fails the step as soon as the file is read), an id also matches through
its vendor ids, and an entry whose id is found but at none of its paths is kept whole. A due entry
outside `vulnerabilities` (a secret, a licence, a misconfiguration) fails the step, since no image
scan can verify it.

The scan is trivy-gate's, less the exceptions: `--config ""`, `--ignorefile ""`, `--scanners
vuln`, the same `severity` and `ignore-unfixed`, and no `TRIVY_*` variable but the registry
credentials.

## The pull request

Every commit the action makes carries a `Trivyignore-Refresh-Blob: <sha>` trailer naming the blob it
wrote, and goes through the contents API, so the commit is the token's identity. An open pull
request from `branch` is the action's own when every one of its commits carries the trailer and the
file on the branch is the blob the last one names. Then a newer refresh is committed **on top**, and
the contents API refuses the commit if the file changed after it was read; one that already proposes
the same file gets no commit (`up-to-date`). The action writes only its own section of the
description, between `<!-- trivyignore-refresh:start -->` and `<!-- trivyignore-refresh:end -->`,
and only when that section changes: notes written outside it are kept. Any other open pull request
from the branch (a commit without the trailer, an amended file, another base, more than one) is
never touched (`left-alone`, with a warning). Only a branch with no open pull request is reset, to
the checked-out commit. `branch` may be neither the base nor the default branch.

The check step copies the ignore file into `RUNNER_TEMP`, and the refresh reads that copy, so
nothing written into the checkout afterwards (setup-trivy's installer works there) can change it;
before publishing, the copy must match the committed file at `HEAD`. Every input is checked before
Trivy is downloaded, and nothing is downloaded when nothing is due. setup-trivy checks Trivy's
repository out into the workspace's `trivy/` and deletes it afterwards, so the action refuses to
run when a `trivy/` already exists there.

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
| `branch` | no | `trivyignore-refresh` | The pull request's branch; neither the base nor the default branch. |
| `base-branch` | no | `""` | The pull request's base. Empty: the default branch. |
| `commit-message` | no | `chore(trivy): refresh the expiring Trivy exceptions` | The commit message; its first line is the title. |
| `dry-run` | no | `false` | `true`: print the account and a diff of the refreshed file, open nothing. |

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
