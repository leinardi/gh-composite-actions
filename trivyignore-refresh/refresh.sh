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
# SOFTWARE.#
# The steps of trivyignore-refresh around refresh.py:
#
#   refresh.sh check
#       Writes due=<n> to $GITHUB_OUTPUT: how many entries of IGNOREFILE expire within WINDOW_DAYS
#       days (or already have). Fails on an entry without a valid expired_at.
#   refresh.sh run
#       Scans every image in IMAGES with Trivy the way trivy-gate does, but without the ignore
#       file, rewrites IGNOREFILE with refresh.py, and opens or updates a pull request with the
#       result on BRANCH (unless DRY_RUN is true, which only prints the diff and the summary).
#
# Environment: IGNOREFILE, WINDOW_DAYS, EXTEND_DAYS, IMAGES (one "reference [platform]" per line),
# SEVERITY, IGNORE_UNFIXED, DRY_RUN, and for the pull request GH_TOKEN, REPOSITORY (owner/name),
# BASE_BRANCH (empty: the repository's default branch), BRANCH, COMMIT_MESSAGE. TODAY (YYYY-MM-DD)
# overrides the date and TRIVY, GH and PYTHON the commands, for tests. Exit status: 0 on success
# (including "nothing due" and "the pull request is already up to date"), 1 on a failure, 2 on a bad
# input. Every failure says that nothing was changed, or what was.

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
trivy="${TRIVY:-trivy}"
gh="${GH:-gh}"
python="${PYTHON:-python3}"

usage_error() {
	echo "::error::$1 Nothing was changed." >&2
	exit 2
}

fail() {
	echo "::error::$1" >&2
	exit 1
}

mode="${1:-}"
[[ $# -eq 1 && (${mode} == check || ${mode} == run) ]] || usage_error "usage: refresh.sh check|run."

ignorefile="${IGNOREFILE-.trivyignore.yaml}"
window="${WINDOW_DAYS-10}"
extend="${EXTEND_DAYS-30}"
today="${TODAY:-$(date -u +%F)}"
[[ -n ${ignorefile} ]] || usage_error "IGNOREFILE is empty."
[[ ${window} =~ ^[0-9]+$ ]] || usage_error "WINDOW_DAYS '${window}' is not a whole number."
[[ ${extend} =~ ^[0-9]+$ ]] || usage_error "EXTEND_DAYS '${extend}' is not a whole number."
# An extension inside the window plus a week is due again by the next weekly run.
((extend >= window + 7)) || usage_error \
	"EXTEND_DAYS (${extend}) must be at least WINDOW_DAYS (${window}) plus 7, or the entries it extends are due again within a week."

output() {
	[[ -z ${GITHUB_OUTPUT:-} ]] || echo "$1" >>"${GITHUB_OUTPUT}"
}

if [[ ! -f ${ignorefile} ]]; then
	echo "No ${ignorefile}: nothing can expire."
	output "due=0"
	output "result=none"
	exit 0
fi

if [[ ${mode} == check ]]; then
	line="$("${python}" "${here}/refresh.py" check "${ignorefile}" "${today}" "${window}")" ||
		fail "${ignorefile} has an entry without a valid expired_at (above). Nothing was changed."
	due="${line#due=}"
	[[ ${due} =~ ^[0-9]+$ ]] || fail "refresh.py check printed '${line}'. Nothing was changed."
	output "due=${due}"
	if ((due == 0)); then
		echo "${ignorefile}: no entry expires within ${window} days of ${today}."
		output "result=none"
	else
		echo "${ignorefile}: ${due} entries expire within ${window} days of ${today}: refreshing them."
	fi
	exit 0
fi

severity="${SEVERITY-HIGH,CRITICAL}"
ignore_unfixed="${IGNORE_UNFIXED-true}"
dry_run="${DRY_RUN-false}"
branch="${BRANCH-trivyignore-refresh}"
commit_message="${COMMIT_MESSAGE-chore(trivy): refresh the expiring Trivy exceptions}"
[[ ${severity} =~ ^(UNKNOWN|LOW|MEDIUM|HIGH|CRITICAL)(,(UNKNOWN|LOW|MEDIUM|HIGH|CRITICAL))*$ ]] ||
	usage_error "SEVERITY '${severity}' is not a comma-separated list of UNKNOWN, LOW, MEDIUM, HIGH and CRITICAL."
[[ ${ignore_unfixed} == true || ${ignore_unfixed} == false ]] ||
	usage_error "IGNORE_UNFIXED '${ignore_unfixed}' is neither true nor false."
[[ ${dry_run} == true || ${dry_run} == false ]] || usage_error "DRY_RUN '${dry_run}' is neither true nor false."
images=()
platforms=()
while IFS= read -r line; do
	line="${line#"${line%%[![:space:]]*}"}"
	line="${line%"${line##*[![:space:]]}"}"
	[[ -n ${line} && ${line} != \#* ]] || continue
	read -r reference platform extra <<<"${line}"
	[[ -z ${extra:-} ]] || usage_error "IMAGES line '${line}' is not 'reference [platform]'."
	[[ ${reference} != -* ]] || usage_error "IMAGES reference '${reference}' starts with '-'."
	if [[ -n ${platform:-} ]]; then
		[[ ${platform} =~ ^[a-z0-9]+/[a-z0-9_]+(/[a-z0-9]+)?$ ]] ||
			usage_error "IMAGES platform '${platform}' is not one os/arch[/variant]."
	fi
	images+=("${reference}")
	platforms+=("${platform:-}")
done <<<"${IMAGES:-}"
((${#images[@]} > 0)) || usage_error "IMAGES names no image: every entry would look unneeded."
if [[ ${dry_run} == false ]]; then
	[[ -n ${GH_TOKEN:-} ]] || usage_error "GH_TOKEN is empty: the pull request cannot be opened."
	[[ ${REPOSITORY:-} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage_error "REPOSITORY '${REPOSITORY:-}' is not owner/name."
	[[ ${branch} =~ ^[A-Za-z0-9._/-]+$ && ${branch} != */ && ${branch} != /* ]] || usage_error "BRANCH '${branch}' is not a branch name."
	[[ -n ${commit_message} ]] || usage_error "COMMIT_MESSAGE is empty."
fi
command -v jq >/dev/null || fail "jq is not on PATH. Nothing was changed."

work="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/trivyignore-refresh"
rm -rf "${work}"
mkdir -p "${work}"

# The gate's own flags, less its exceptions: no ignore file, no trivy.yaml, no TRIVY_* setting
# but the registry credentials (trivy-gate/scan-findings.sh says why each matters).
flags=(--config "" --ignorefile "" --scanners vuln --severity "${severity}")
[[ ${ignore_unfixed} == true ]] && flags+=(--ignore-unfixed)
trivy_env=(env)
while IFS= read -r name; do
	case "${name}" in
	TRIVY_USERNAME | TRIVY_PASSWORD | TRIVY_REGISTRY_TOKEN) ;;
	TRIVY_*) trivy_env+=(-u "${name}") ;;
	esac
done < <(compgen -e)

reports=()
for index in "${!images[@]}"; do
	report="${work}/report-${index}.json"
	platform_flags=()
	[[ -z ${platforms[index]} ]] || platform_flags=(--platform "${platforms[index]}")
	echo "Scanning ${images[index]}${platforms[index]:+ (${platforms[index]})} without ${ignorefile}"
	"${trivy_env[@]}" "${trivy}" image "${flags[@]}" "${platform_flags[@]}" --format json \
		--output "${report}" "${images[index]}" ||
		fail "Trivy could not scan ${images[index]}. Nothing was changed."
	jq -e 'type == "object" and has("SchemaVersion")' "${report}" >/dev/null 2>&1 ||
		fail "Trivy's report for ${images[index]} is not a Trivy JSON report. Nothing was changed."
	reports+=("${report}")
done

refreshed="${work}/refreshed.yaml"
summary="${work}/summary.md"
"${python}" "${here}/refresh.py" apply "${ignorefile}" "${today}" "${window}" "${extend}" \
	"${refreshed}" "${summary}" "${reports[@]}" ||
	fail "refresh.py could not refresh ${ignorefile} (above). Nothing was changed."

if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
	{
		echo "## ${ignorefile} refresh"
		echo
		cat "${summary}"
	} >>"${GITHUB_STEP_SUMMARY}"
fi
cat "${summary}"
if cmp -s "${ignorefile}" "${refreshed}"; then
	fail "The refresh left ${ignorefile} unchanged, yet entries are due. Nothing was changed."
fi
diff -u "${ignorefile}" "${refreshed}" || true

if [[ ${dry_run} == true ]]; then
	echo "Dry run: no pull request."
	output "result=dry-run"
	exit 0
fi

# The pull request. The branch belongs to this action: it is reset to the commit the refresh read
# (HEAD), unless an open pull request on it carries a commit someone else made.
api() {
	"${gh}" api -H "Accept: application/vnd.github+json" "$@"
}
head_sha="$(git rev-parse HEAD)" || fail "Not in a git checkout. Nothing was changed."
blob="$(git rev-parse "HEAD:${ignorefile}")" || fail "${ignorefile} is not committed at HEAD. Nothing was changed."
owner="${REPOSITORY%%/*}"
base="${BASE_BRANCH:-}"
if [[ -z ${base} ]]; then
	base="$(api "repos/${REPOSITORY}" --jq .default_branch)" ||
		fail "Could not read ${REPOSITORY}'s default branch. Nothing was changed."
fi
title="${commit_message%%$'\n'*}"

pulls="$(api "repos/${REPOSITORY}/pulls?state=open&head=${owner}:${branch}&base=${base}")" ||
	fail "Could not list the open pull requests from ${branch}. Nothing was changed."
number="$(jq -r 'if type == "array" then (.[0].number // "") else error("not a list") end' <<<"${pulls}")" ||
	fail "The pull request list is not a JSON list. Nothing was changed."
if [[ -n ${number} ]]; then
	commits="$(api "repos/${REPOSITORY}/pulls/${number}/commits?per_page=100")" ||
		fail "Could not list pull request #${number}'s commits. Nothing was changed."
	foreign="$(jq -r --arg title "${title}" '[.[] | select((.commit.message | split("\n")[0]) != $title)] | length' <<<"${commits}")" ||
		fail "Pull request #${number}'s commits are not a JSON list. Nothing was changed."
	if [[ ${foreign} != 0 ]]; then
		echo "::warning::Pull request #${number} on ${branch} has commits this action did not make; it is left as it is. Review it, or close it to let the next run open a fresh one."
		output "result=left-alone"
		output "pr-number=${number}"
		exit 0
	fi
	current="$(api "repos/${REPOSITORY}/contents/${ignorefile}?ref=${branch}" --jq .sha)" ||
		fail "Could not read ${ignorefile} on ${branch}. Nothing was changed."
	if [[ ${current} == "$(git hash-object "${refreshed}")" ]]; then
		echo "Pull request #${number} already proposes this file."
		output "result=up-to-date"
		output "pr-number=${number}"
		exit 0
	fi
fi

if api "repos/${REPOSITORY}/git/ref/heads/${branch}" >/dev/null 2>&1; then
	api -X PATCH "repos/${REPOSITORY}/git/refs/heads/${branch}" -f sha="${head_sha}" -F force=true >/dev/null ||
		fail "Could not reset ${branch} to ${head_sha}. Nothing was changed."
else
	api -X POST "repos/${REPOSITORY}/git/refs" -f ref="refs/heads/${branch}" -f sha="${head_sha}" >/dev/null ||
		fail "Could not create ${branch} at ${head_sha}. Nothing was changed."
fi
base64 -w0 "${refreshed}" >"${work}/content.b64"
jq -n --arg message "${commit_message}" --arg branch "${branch}" --arg sha "${blob}" \
	--rawfile content "${work}/content.b64" '{message: $message, branch: $branch, sha: $sha, content: $content}' \
	>"${work}/put.json"
api -X PUT "repos/${REPOSITORY}/contents/${ignorefile}" --input "${work}/put.json" >/dev/null ||
	fail "Could not commit ${ignorefile} to ${branch} (the branch now points at ${head_sha}). No pull request was opened or changed."

{
	cat "${summary}"
	echo
	echo "Opened by the scheduled scan's trivyignore-refresh (leinardi/gh-composite-actions); it resets \`${branch}\` on its next run unless someone else has pushed to it."
} >"${work}/body.md"
if [[ -n ${number} ]]; then
	api -X PATCH "repos/${REPOSITORY}/pulls/${number}" -F body=@"${work}/body.md" >/dev/null ||
		fail "Committed to ${branch}, but could not update pull request #${number}'s description."
	echo "Updated pull request #${number}."
	output "result=updated"
else
	number="$(api -X POST "repos/${REPOSITORY}/pulls" -f title="${title}" -f head="${branch}" -f base="${base}" \
		-F body=@"${work}/body.md" --jq .number)" ||
		fail "Committed to ${branch}, but could not open the pull request."
	echo "Opened pull request #${number}."
	output "result=opened"
fi
output "pr-number=${number}"
