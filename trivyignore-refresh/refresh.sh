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
#       days (or already have), and keeps a copy of IGNOREFILE in RUNNER_TEMP that run reads, so
#       nothing written into the checkout later (a tool installer) can change what is refreshed.
#       Fails on an entry without a valid expired_at.
#   refresh.sh validate
#       Checks every input run reads, before anything is downloaded.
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
[[ $# -eq 1 && (${mode} == check || ${mode} == validate || ${mode} == run) ]] ||
	usage_error "usage: refresh.sh check|validate|run."

ignorefile="${IGNOREFILE-.trivyignore.yaml}"
window="${WINDOW_DAYS-10}"
extend="${EXTEND_DAYS-30}"
today="${TODAY:-$(date -u +%F)}"
[[ -n ${ignorefile} ]] || usage_error "IGNOREFILE is empty."
# At most four significant digits, checked before any arithmetic could wrap a longer one.
[[ ${window} =~ ^0*[0-9]{1,4}$ ]] || usage_error "WINDOW_DAYS '${window}' is not a whole number up to 3650."
[[ ${extend} =~ ^0*[0-9]{1,4}$ ]] || usage_error "EXTEND_DAYS '${extend}' is not a whole number up to 3650."
# Decimal, as refresh.py reads them: Bash would take 010 for octal 8.
window=$((10#${window}))
extend=$((10#${extend}))
((window <= 3650 && extend <= 3650)) || usage_error "WINDOW_DAYS and EXTEND_DAYS must be at most 3650."
# An extension inside the window plus a week is due again by the next weekly run.
((extend >= window + 7)) || usage_error \
	"EXTEND_DAYS (${extend}) must be at least WINDOW_DAYS (${window}) plus 7, or the entries it extends are due again within a week."

output() {
	[[ -z ${GITHUB_OUTPUT:-} ]] || echo "$1" >>"${GITHUB_OUTPUT}"
}

snapshot="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/trivyignore-refresh-input.yaml"

if [[ ${mode} == check ]]; then
	rm -f "${snapshot}"
	if [[ ! -f ${ignorefile} ]]; then
		echo "No ${ignorefile}: nothing can expire."
		output "due=0"
		output "result=none"
		exit 0
	fi
	cp "${ignorefile}" "${snapshot}"
	line="$("${python}" "${here}/refresh.py" check "${snapshot}" "${today}" "${window}")" ||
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
if [[ ${mode} == validate ]]; then
	# setup-trivy checks Trivy's repository out into the workspace's trivy/ and deletes it after:
	# a directory of the caller's there would be replaced.
	[[ ! -e ${GITHUB_WORKSPACE:-.}/trivy ]] || usage_error \
		"${GITHUB_WORKSPACE:-.}/trivy exists, and setup-trivy would replace it with its own checkout."
	echo "The inputs are valid."
	exit 0
fi
[[ -f ${snapshot} ]] || fail "No copy of ${ignorefile} from the check step (${snapshot}). Nothing was changed."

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
"${python}" "${here}/refresh.py" apply "${snapshot}" "${today}" "${window}" "${extend}" \
	"${refreshed}" "${summary}" "${reports[@]}" ||
	fail "refresh.py could not refresh ${ignorefile} (above). Nothing was changed."

# What the refreshed file leaves uncovered is Trivy's to say: each report again, through the
# refreshed file, as the gate would apply it.
: >"${work}/uncovered"
for index in "${!reports[@]}"; do
	"${trivy_env[@]}" "${trivy}" convert --config "" --ignorefile "${refreshed}" --format json \
		--output "${work}/left-${index}.json" "${reports[index]}" ||
		fail "Trivy could not apply the refreshed file to ${images[index]}'s report. Nothing was changed."
	jq -r '.Results[]? | . as $result | ($result.Vulnerabilities // [])[]
		| "\(.VulnerabilityID) \(.PkgName)@\(.InstalledVersion) \(if (.PkgPath // "") == "" then $result.Target else .PkgPath end)"' \
		"${work}/left-${index}.json" >>"${work}/uncovered" ||
		fail "Trivy's converted report for ${images[index]} is not a Trivy JSON report. Nothing was changed."
done
if [[ -s ${work}/uncovered ]]; then
	{
		echo
		echo "**Not covered by any entry**, per Trivy with the refreshed file: the gate fails on these"
		echo "whatever this pull request does; fix them, or add a reviewed entry by hand:"
		echo
		echo '```text'
		sort -u "${work}/uncovered"
		echo '```'
	} >>"${summary}"
fi

if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
	{
		echo "## ${ignorefile} refresh"
		echo
		cat "${summary}"
	} >>"${GITHUB_STEP_SUMMARY}"
fi
cat "${summary}"
if cmp -s "${snapshot}" "${refreshed}"; then
	fail "The refresh left ${ignorefile} unchanged, yet entries are due. Nothing was changed."
fi
diff -u --label "${ignorefile}" --label "${ignorefile} (refreshed)" "${snapshot}" "${refreshed}" || true

if [[ ${dry_run} == true ]]; then
	echo "Dry run: no pull request."
	output "result=dry-run"
	exit 0
fi

# The pull request. A commit of this action carries a Trivyignore-Refresh-Blob trailer naming the
# blob it wrote. An open pull request is this action's when every commit carries one and the file
# on its branch is the blob the last one names; then the refreshed file is committed on top, and
# the contents API refuses the commit if the file changed since it was read. Any other open pull
# request from the branch is left alone. Only a branch with no open pull request is reset, to the
# commit the refresh read (HEAD).
api() {
	"${gh}" api -H "Accept: application/vnd.github+json" "$@"
}
head_sha="$(git rev-parse HEAD)" || fail "Not in a git checkout. Nothing was changed."
blob="$(git rev-parse "HEAD:${ignorefile}")" || fail "${ignorefile} is not committed at HEAD. Nothing was changed."
[[ "$(git hash-object "${snapshot}")" == "${blob}" ]] ||
	fail "${ignorefile} in the checkout differs from HEAD's: the refresh would not be based on a commit. Nothing was changed."
new_blob="$(git hash-object "${refreshed}")"
owner="${REPOSITORY%%/*}"
default="$(api "repos/${REPOSITORY}" --jq .default_branch)" ||
	fail "Could not read ${REPOSITORY}'s default branch. Nothing was changed."
[[ -n ${default} ]] || fail "${REPOSITORY} has no default branch. Nothing was changed."
base="${BASE_BRANCH:-${default}}"
[[ ${branch} != "${base}" && ${branch} != "${default}" ]] ||
	fail "BRANCH '${branch}' is the base or the default branch: the refresh only commits to a branch of its own. Nothing was changed."
title="${commit_message%%$'\n'*}"
trailer="Trivyignore-Refresh-Blob: ${new_blob}"

{
	cat "${summary}"
	echo
	echo "Opened by the scheduled scan's trivyignore-refresh (leinardi/gh-composite-actions). Its next run commits on top of this branch while only its own commits are here; a commit of anyone else's stops it from touching the pull request. It rewrites only this section of the description."
} >"${work}/section.md"
# describe CURRENT: the description to send, in body.md: CURRENT with its generated section
# replaced; returns 1 when that changes nothing.
describe() {
	local verdict
	verdict="$(printf '%s' "$1" | "${python}" "${here}/refresh.py" body - "${work}/section.md" "${work}/body.md")" ||
		fail "Could not compose the pull request description (above). Nothing more was changed."
	case "${verdict}" in
	changed) return 0 ;;
	unchanged) return 1 ;;
	*) fail "Composing the pull request description answered '${verdict}', not changed or unchanged. Nothing more was changed." ;;
	esac
}

pulls="$(api "repos/${REPOSITORY}/pulls?state=open&head=${owner}:${branch}&per_page=100")" ||
	fail "Could not list the open pull requests from ${branch}. Nothing was changed."
jq -e 'type == "array"' <<<"${pulls}" >/dev/null 2>&1 ||
	fail "The pull request list is not a JSON list. Nothing was changed."
count="$(jq length <<<"${pulls}")"
number=""
left_alone() {
	echo "::warning::$1 It is left as it is: review it, or close it to let the next run open a fresh one."
	output "result=left-alone"
	[[ -z ${number} ]] || output "pr-number=${number}"
	exit 0
}
if ((count > 1)); then
	left_alone "${count} open pull requests come from ${branch}."
elif ((count == 1)); then
	number="$(jq -r '.[0].number' <<<"${pulls}")"
	[[ ${number} =~ ^[0-9]+$ ]] || fail "The open pull request has no number. Nothing was changed."
	[[ "$(jq -r '.[0].base.ref' <<<"${pulls}")" == "${base}" ]] ||
		left_alone "Pull request #${number} from ${branch} targets another base than ${base}."
	commits="$(api "repos/${REPOSITORY}/pulls/${number}/commits?per_page=100")" ||
		fail "Could not list pull request #${number}'s commits. Nothing was changed."
	last="$(jq -r '
		if type != "array" or length == 0 then error("not a list") else . end
		| [.[] | .commit.message | [scan("(?m)^Trivyignore-Refresh-Blob: ([0-9a-f]{40})$")[0]] | last]
		| if any(. == null) then "foreign" else last end
	' <<<"${commits}")" || fail "Pull request #${number}'s commits are not a JSON list. Nothing was changed."
	current="$(api "repos/${REPOSITORY}/contents/${ignorefile}?ref=${branch}" --jq .sha)" ||
		fail "Could not read ${ignorefile} on ${branch}. Nothing was changed."
	[[ ${last} != foreign && ${last} == "${current}" ]] ||
		left_alone "Pull request #${number} on ${branch} has commits this action did not make."
	current_body="$(jq -r '.[0].body // ""' <<<"${pulls}")"
	if [[ ${current} == "${new_blob}" ]]; then
		# The file is there; its generated section may not be, if an earlier run failed after the
		# commit. Only that section is written, and only when it differs.
		if describe "${current_body}"; then
			api -X PATCH "repos/${REPOSITORY}/pulls/${number}" -F body=@"${work}/body.md" >/dev/null ||
				fail "Pull request #${number} already proposes this file, but its description could not be updated."
		fi
		echo "Pull request #${number} already proposes this file."
		output "result=up-to-date"
		output "pr-number=${number}"
		exit 0
	fi
	parent_blob="${current}"
else
	if api "repos/${REPOSITORY}/git/ref/heads/${branch}" >/dev/null 2>&1; then
		api -X PATCH "repos/${REPOSITORY}/git/refs/heads/${branch}" -f sha="${head_sha}" -F force=true >/dev/null ||
			fail "Could not reset ${branch} to ${head_sha}. Nothing was changed."
	else
		api -X POST "repos/${REPOSITORY}/git/refs" -f ref="refs/heads/${branch}" -f sha="${head_sha}" >/dev/null ||
			fail "Could not create ${branch} at ${head_sha}. Nothing was changed."
	fi
	parent_blob="${blob}"
fi

base64 -w0 "${refreshed}" >"${work}/content.b64"
jq -n --arg message "${commit_message}"$'\n\n'"${trailer}" --arg branch "${branch}" --arg sha "${parent_blob}" \
	--rawfile content "${work}/content.b64" '{message: $message, branch: $branch, sha: $sha, content: $content}' \
	>"${work}/put.json"
api -X PUT "repos/${REPOSITORY}/contents/${ignorefile}" --input "${work}/put.json" >/dev/null ||
	fail "Could not commit ${ignorefile} to ${branch} (it may have changed since it was read). No pull request was opened or changed."

if [[ -n ${number} ]]; then
	if describe "${current_body}"; then
		api -X PATCH "repos/${REPOSITORY}/pulls/${number}" -F body=@"${work}/body.md" >/dev/null ||
			fail "Committed to ${branch}, but could not update pull request #${number}'s description."
	fi
	echo "Updated pull request #${number}."
	output "result=updated"
else
	describe "" || true
	number="$(api -X POST "repos/${REPOSITORY}/pulls" -f title="${title}" -f head="${branch}" -f base="${base}" \
		-F body=@"${work}/body.md" --jq .number)" ||
		fail "Committed to ${branch}, but could not open the pull request."
	echo "Opened pull request #${number}."
	output "result=opened"
fi
output "pr-number=${number}"
