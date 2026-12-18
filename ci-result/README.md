# ci-result

The verdict of the one required CI check: the job that needs every other job of the workflow. It
fails unless each of them succeeded, or was skipped for a reason the run allows. GitHub counts a
skipped required check as passing and says nothing about a job that is missing from `needs`, so a
plain `needs:` is not a gate.

## What fails

- **The needed jobs are not the expected ones.** `needs` must hold a result for exactly the jobs of
  `jobs`. A gate dropped from the caller's `needs` could otherwise fail without failing this check.
- **A job that did not succeed:** `failure`, `cancelled`, `skipped` with no rule that allows it, or
  any other result, such as the `abandoned` GitHub reports for a job no runner picked up. A job with
  no result at all fails as a missing job.
- **Inputs that cannot be right:** an empty `jobs`, a job named twice, a rule for a job that `jobs`
  does not name, a rule for the changes job, an unknown condition.

## Allowed skips

`skips` holds `<job>[,<job>...]:<condition>` rules. A skipped job passes when one of its rules
holds:

| Condition | Holds when |
| --- | --- |
| `code`, `heavy` | the event is a pull request, and the changes job succeeded with that output exactly `false` |
| `deps` | the changes job succeeded with `deps` exactly `false`, on any event |
| `non-pr` | the event is not a pull request |

`FALSE`, an empty value or a changes job that failed allows no skip. The outputs are those of
[`ci-changes`](../ci-changes/README.md), read from `needs`.

## Inputs

| Input | Default | Description |
| --- | --- | --- |
| `needs` | (required) | `${{ toJSON(needs) }}` of the calling job. |
| `jobs` | (required) | Every job the calling job must need, separated by spaces or line breaks. |
| `skips` | none | The skips to accept. |
| `changes-job` | `changes` | The job whose outputs decide the skips. |

## Permissions

None. It needs no checkout either, so the verdict does not run a script of the commit under test.

## Usage

```yaml
ci-result:
  if: always()
  needs: [changes, pre-commit-all, conventional-commits, rust, image, audit]
  runs-on: ubuntu-latest
  steps:
    - uses: leinardi/gh-composite-actions/ci-result@<sha> # vX.Y.Z
      with:
        needs: ${{ toJSON(needs) }}
        jobs: changes pre-commit-all conventional-commits rust image audit
        skips: rust,image:code audit:deps conventional-commits:non-pr
```

`if: always()` is required: without it a failed job skips this one, and GitHub counts the skipped
check as passing. The step itself must have no condition.

The logic is `ci-result.sh`; `ci-result.test.sh` holds its table of verdicts.
