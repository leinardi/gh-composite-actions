#!/usr/bin/env bash
#
# MIT License
#
# Copyright (c) 2026 Roberto Leinardi
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.
#
# Tests for ci-result.sh: a table of needs contexts and the verdict each must get. Plain bash and
# jq, no network.
#
# Run: bash ci-result/ci-result.test.sh

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="${here}/ci-result.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

all=(changes pre-commit-all conventional-commits rust image e2e audit)
default_skips="rust,image:code
  e2e:heavy audit:deps conventional-commits:non-pr"
passed=0
failed=0

# needs CODE DEPS HEAVY [JOB=RESULT...]: the needs context, every job of ${all} successful but those
# named.
needs() {
	local code="$1" deps="$2" heavy="$3"
	shift 3
	# shellcheck disable=SC2016 # the $ are jq's
	jq -cn --arg code "${code}" --arg deps "${deps}" --arg heavy "${heavy}" --arg all "${all[*]}" '
		($ARGS.positional | map(split("=") | {key: .[0], value: .[1]}) | from_entries) as $results
		| $all | split(" ")
		| map({key: ., value: {result: ($results[.] // "success"), outputs: {}}}) | from_entries
		| if has("changes") then .changes.outputs = {code: $code, deps: $deps, heavy: $heavy} else . end
	' --args "$@"
}

# check NAME pass|fail EVENT NEEDS [MESSAGE]: with JOBS from ${jobs-} or ${all}, SKIPS from ${skips-}.
check() {
	local status=0 verdict=ok
	EVENT="$3" NEEDS="$4" JOBS="${jobs-${all[*]}}" SKIPS="${skips-${default_skips}}" \
		CHANGES_JOB="${changes_job-changes}" "${script}" >"${work}/log" 2>&1 || status=$?
	if [[ "$2" == pass && ${status} -ne 0 ]]; then
		verdict="failed"
	elif [[ "$2" == fail && ${status} -ne 1 ]]; then
		verdict="exit ${status}, not 1"
	elif [[ "$2" == fail ]] && ! grep -q '^::error::ci-result: ' "${work}/log"; then
		verdict="no error message"
	elif [[ -n "${5:-}" ]] && ! grep -qF -- "$5" "${work}/log"; then
		verdict="no '$5' in the log"
	fi
	if [[ "${verdict}" == ok ]]; then
		passed=$((passed + 1))
	else
		failed=$((failed + 1))
		echo "FAIL: $1: ${verdict}" >&2
		sed 's/^/    /' "${work}/log" >&2
	fi
}

pr=pull_request

# --- results ------------------------------------------------------------------------------------

check "every job succeeded" pass "${pr}" "$(needs true true true)"
for job in "${all[@]}"; do
	for result in failure cancelled; do
		check "${job}: ${result}" fail "${pr}" "$(needs false false false "${job}=${result}")" "${job}: ${result}"
	done
done
check "pre-commit-all skipped, which no rule allows" fail "${pr}" "$(needs false false false pre-commit-all=skipped)"

# --- the code and heavy skips -------------------------------------------------------------------

code_skips=(rust=skipped image=skipped)
check "code=false" pass "${pr}" "$(needs false true true "${code_skips[@]}")"
check "one of the jobs of a code rule" pass "${pr}" "$(needs false true true image=skipped)"
check "code=true" fail "${pr}" "$(needs true false false "${code_skips[@]}")"
check "no code decision" fail "${pr}" "$(needs "" false false "${code_skips[@]}")"
check "code=FALSE" fail "${pr}" "$(needs FALSE false false "${code_skips[@]}")"
check "code=false on a push" fail push "$(needs false false false "${code_skips[@]}")"
check "heavy=false" pass "${pr}" "$(needs true true false e2e=skipped)"
check "heavy=true" fail "${pr}" "$(needs false false true e2e=skipped)"
check "heavy=false on a push" fail push "$(needs true true false e2e=skipped)"
check "a code skip on heavy=false alone" fail "${pr}" "$(needs true true false rust=skipped)"
check "code as a JSON boolean" fail "${pr}" \
	"$(needs x true true rust=skipped | jq -c '.changes.outputs.code = false')"
check "no outputs at all" fail "${pr}" \
	"$(needs x true true rust=skipped | jq -c 'del(.changes.outputs)')"

# --- the audit skip -----------------------------------------------------------------------------

check "deps=false" pass "${pr}" "$(needs true false true audit=skipped)"
check "deps=false on a push" pass push "$(needs true false true audit=skipped)"
check "deps=true" fail "${pr}" "$(needs false true false audit=skipped)"
check "no deps decision" fail push "$(needs true "" true audit=skipped)"
check "deps=FALSE" fail push "$(needs true FALSE true audit=skipped)"

# --- conventional-commits -----------------------------------------------------------------------

check "skipped on a push" pass push "$(needs true false true conventional-commits=skipped audit=skipped)"
check "skipped on a pull request" fail "${pr}" "$(needs false false false conventional-commits=skipped)"

# --- the changes job ----------------------------------------------------------------------------

for result in failure cancelled skipped; do
	check "changes: ${result}" fail "${pr}" "$(needs true true true "changes=${result}")" "changes: ${result}"
	check "changes: ${result}, its outputs still false" fail "${pr}" \
		"$(needs false false false "changes=${result}" "${code_skips[@]}" audit=skipped)" "rust: skipped"
done
changes_job=decide
check "another changes-job that jobs does not name" fail "${pr}" "$(needs false false false)"
unset changes_job

# --- the needs are the jobs expected ------------------------------------------------------------

for dropped in "${all[@]}"; do
	for event in pull_request push; do
		check "${dropped} missing from needs on a ${event}" fail "${event}" \
			"$(needs false false false | jq -c --arg job "${dropped}" 'del(.[$job])')" "${dropped}: not in this job's needs"
	done
done
check "a needed job that jobs does not name" fail "${pr}" \
	"$(needs true true true | jq -c '.another = {result: "success", outputs: {}}')" "another: needed, but not one of jobs"
check "a job with no result" fail "${pr}" "$(needs true true true | jq -c 'del(.rust.result)')" "rust: no result"
# Any other result is a job that did not succeed, named with its result: GitHub reports "abandoned"
# for a job no runner picked up, and a spelling it never gives must not pass either.
check "a job GitHub abandoned" fail "${pr}" "$(needs true true true rust=abandoned)" "rust: abandoned"
check "a job with a result GitHub does not give" fail "${pr}" "$(needs true true true rust=SUCCESS)" "rust: SUCCESS"
check "no needs" fail "${pr}" ""
check "empty needs" fail "${pr}" "{}"
check "needs that are an array" fail "${pr}" "[]"
check "needs that are no JSON" fail "${pr}" "{"
check "needs that are two documents" fail "${pr}" "$(needs true true true)$(needs true true true)"
check "a job that is no object" fail "${pr}" '{"changes":"success"}'

# --- the inputs ---------------------------------------------------------------------------------

check "no event" fail "" "$(needs true true true)"
jobs=""
check "no jobs" fail "${pr}" "$(needs true true true)" "jobs is empty"
jobs="   "
check "blank jobs" fail "${pr}" "{}" "jobs is empty"
jobs="${all[*]} rust"
check "a job named twice" fail "${pr}" "$(needs true true true)"
jobs="${all[*]/rust/ru.st}"
check "a job that is no job id" fail "${pr}" "$(needs true true true)"
jobs="$(printf '%s\n' "${all[@]}")"
check "jobs on lines of their own" pass "${pr}" "$(needs true true true)"
unset jobs

for bad in "ghost:code" "rust" "rust:" ":code" "rust:never" "rust,:code" "rust:code:deps" "*:code" \
	"changes:deps" "rust,changes:code" "changes:non-pr"; do
	skips="${bad}"
	check "the skip rule '${bad}'" fail "${pr}" "$(needs true true true)" "skips"
done
skips=""
check "no skip rule, every job successful" pass "${pr}" "$(needs true true true)"
check "no skip rule, a skip" fail push "$(needs false false false conventional-commits=skipped)"
skips="audit:deps audit:code"
check "two rules for one job: either allows the skip" pass "${pr}" "$(needs false true true audit=skipped)"
check "two rules for one job: neither holds" fail "${pr}" "$(needs true true true audit=skipped)"

# A workflow with no changes job can still skip by event.
all=(pre-commit-all conventional-commits)
skips="conventional-commits:non-pr"
check "no changes job" pass push "$(needs "" "" "" conventional-commits=skipped)"
skips="pre-commit-all:code"
check "a decision with no changes job to make it" fail "${pr}" "$(needs "" "" "")" "does not name changes"

echo "ci-result: ${passed} passed, ${failed} failed"
[[ ${failed} -eq 0 && ${passed} -gt 0 ]]
