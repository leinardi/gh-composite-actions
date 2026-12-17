# ci-changes

Decides which CI jobs a pull request cannot affect, so they can be skipped. The decision comes from
the commit the run checked out, never from the pull request's live file list: a re-run of an older
commit decides the same thing again, whatever was pushed since.

Skipping a gate is only safe when the decision fails closed, so anything the action cannot establish
makes every output `true`, with a warning that says why.

## The decision

- **Off a pull request** (a push, a dispatch, a schedule): `code` and `heavy` are `true` and `deps`
  is `false`. A push is checked whole for the release that may follow it. Only the dependency audit
  is left out: a newly published advisory must not turn the default branch red, so the release and a
  scheduled scan check the advisories instead.
- **On a pull request:** `HEAD` must be the merge commit GitHub built, with exactly two parents, the
  second the pull request's head. The paths it changes against its first parent, both ends of a move
  included, are matched with the rules file **of that first parent**. A pull request that edits the
  rules is therefore judged by the base's, and runs everything.

Every output is `true` when `HEAD` is not such a merge commit, a parent or a tree was not fetched,
the diff fails or lists nothing, the base has no rules file or a malformed one, the pull request
changes the rules file, or a changed path matches no rule. `fetch-depth: 2` is enough. Without it
only `HEAD` is fetched, and everything runs.

## The rules file

```text
# <outputs>  <glob>: the first match wins.
code,deps    Cargo.lock
code,deps    */Cargo.toml
none         docs/*
none         *.md
code         src/*
```

- `<outputs>` is `none`, or a comma-separated list of `code`, `deps` and `heavy`: what a changed
  path matching the rule needs.
- In a `<glob>`, `*` matches any characters, `/` included, and every other character matches itself.
  Letters, digits, spaces and `. _ / @ + - *` are accepted. A glob of `*` alone is refused: with it
  no path would be unknown any more.
- An output that no rule names stays `true`.
- Put the dependency inputs first, so that `docs/*` cannot hide a `docs/example/Cargo.toml`.
- List every path that is known not to be a dependency input. Any other path runs everything.

## Inputs

| Input | Default | Description |
| --- | --- | --- |
| `rules-file` | `.github/ci-changes.rules` | The repository path of the rules file. |

## Outputs

Each is exactly `true` or `false`, in lower case.

| Output | `false` when |
| --- | --- |
| `code` | no changed path needs the build and test jobs |
| `deps` | no changed path is an input of the dependency audit, or the run is not for a pull request |
| `heavy` | no changed path needs the jobs kept for heavier changes, such as image builds |

## Permissions

`contents: read`, for the checkout.

## Usage

```yaml
changes:
  runs-on: ubuntu-latest
  outputs:
    code: ${{ steps.changes.outputs.code }}
    deps: ${{ steps.changes.outputs.deps }}
  steps:
    - uses: actions/checkout@<sha> # vX.Y.Z
      with:
        fetch-depth: 2
        persist-credentials: false
    - id: changes
      uses: leinardi/gh-composite-actions/ci-changes@<sha> # vX.Y.Z

rust:
  needs: changes
  if: ${{ !cancelled() && needs.changes.outputs.code != 'false' }}

audit:
  needs: changes
  if: ${{ !cancelled() && needs.changes.outputs.deps != 'false' }}
```

Skip only on an explicit `false`, and start the condition with `!cancelled()`: a `changes` job that
failed then runs the checks instead of skipping them. [`ci-result`](../ci-result/README.md) accepts
the skips. A required check in a workflow of its own must always report, so there the action is a
step and the later steps carry the condition, never the job.

The logic is `ci-changes.sh`; `ci-changes.test.sh` runs it on scratch merge commits.
