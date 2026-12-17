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
# The verdict of a required check that needs every other CI job: fails unless each of them
# succeeded, or was skipped for a reason the run allows. GitHub counts a skipped required check as
# passing and a job it does not need as nothing at all, so both are checked here.
#
# Environment:
#   NEEDS        the needs context as JSON (toJSON(needs))
#   EVENT        the event's name (github.event_name)
#   JOBS         every job the check must need, separated by white space
#   SKIPS        the skips allowed, "<job>[,<job>...]:<condition>" rules separated by white space
#   CHANGES_JOB  the job whose outputs decide the skips (default changes)
#
# First, NEEDS must hold a result for exactly the jobs of JOBS: one missing from needs would fail
# without failing this check, and one JOBS does not name is a gate nobody decided on. Then every
# job must have succeeded, but for a skipped one that a rule allows. The conditions:
#
#   non-pr       the event is not a pull request
#   code, heavy  the event is a pull request, and the changes job succeeded with that output
#                exactly false
#   deps         the changes job succeeded with deps exactly false, whatever the event
#
# An empty or any other value (FALSE included: jq compares case-sensitively) allows no skip, and the
# changes job itself can never be skipped.

set -euo pipefail

die() {
	echo "::error::ci-result: $*" >&2
	exit 1
}

NEEDS="${NEEDS:-}"
EVENT="${EVENT:-}"
CHANGES_JOB="${CHANGES_JOB-changes}"
JOB_RE='[A-Za-z_][A-Za-z0-9_-]*'

command -v jq >/dev/null || die "jq is not installed"
[[ -n "${EVENT}" ]] || die "the event's name is empty"
[[ "${CHANGES_JOB}" =~ ^${JOB_RE}$ ]] || die "changes-job '${CHANGES_JOB}' is not a job id"

read -r -d '' -a jobs <<<"${JOBS:-}" || true
read -r -d '' -a skips <<<"${SKIPS:-}" || true
[[ ${#jobs[@]} -gt 0 ]] || die "jobs is empty: name every job this check needs"

declare -A expected=()
for job in "${jobs[@]}"; do
	[[ "${job}" =~ ^${JOB_RE}$ ]] || die "jobs: '${job}' is not a job id"
	[[ -z "${expected[${job}]:-}" ]] || die "jobs names ${job} twice"
	expected["${job}"]=1
done

# One "<job>:<condition>" per pair, for jq.
rules=()
for rule in "${skips[@]}"; do
	[[ "${rule}" =~ ^(${JOB_RE}(,${JOB_RE})*):(code|deps|heavy|non-pr)$ ]] ||
		die "skips: '${rule}' is not <job>[,<job>...]:code, :deps, :heavy or :non-pr"
	condition="${BASH_REMATCH[3]}"
	IFS=, read -r -a names <<<"${BASH_REMATCH[1]}"
	for job in "${names[@]}"; do
		[[ -n "${expected[${job}]:-}" ]] || die "skips names ${job}, which jobs does not"
		[[ "${job}" != "${CHANGES_JOB}" ]] || die "skips names ${job}, which decides the skips"
		rules+=("${job}:${condition}")
	done
	[[ "${condition}" == non-pr || -n "${expected[${CHANGES_JOB}]:-}" ]] ||
		die "skips has a ${condition} rule, but jobs does not name ${CHANGES_JOB}, which decides it"
done

# One document: jq -e reports the last one, and the checks below would read each.
jq -es 'length == 1 and (.[0] | type == "object" and all(.[]; type == "object"))' \
	>/dev/null 2>&1 <<<"${NEEDS}" || die "needs is not an object of job results"

wrong="$(jq -r '
	keys as $present
	| $ARGS.positional as $expected
	| (($expected - $present)[] | "\(.): not in this job'"'"'s needs"),
		(($present - $expected)[] | "\(.): needed, but not one of jobs"),
		(to_entries[]
			| select(.value.result | IN("success", "failure", "cancelled", "skipped") | not)
			| "\(.key): no result")
' --args "${jobs[@]}" <<<"${NEEDS}")" || die "needs could not be read"
if [[ -n "${wrong}" ]]; then
	echo "${wrong}"
	die "the needed jobs are not the ones this check expects"
fi

failed="$(jq -r --arg event "${EVENT}" --arg changes "${CHANGES_JOB}" '
	.[$changes] as $decision
	| ($ARGS.positional | map(split(":") | {job: .[0], condition: .[1]})) as $rules
	| def decided($output): $decision.result == "success" and $decision.outputs[$output] == "false";
		def holds:
			if . == "non-pr" then $event != "pull_request"
			elif . == "deps" then decided("deps")
			elif . == "code" or . == "heavy" then $event == "pull_request" and decided(.)
			else false end;
	to_entries[]
	| .key as $job
	| select(.value.result != "success")
	| select(
			(.value.result == "skipped" and any($rules[]; .job == $job and (.condition | holds)))
			| not
		)
	| "\($job): \(.value.result)"
' --args "${rules[@]}" <<<"${NEEDS}")" || die "needs could not be read"
if [[ -n "${failed}" ]]; then
	echo "${failed}"
	die "needed jobs did not succeed"
fi
echo "ci-result: every needed job succeeded, or was skipped for an allowed reason"
