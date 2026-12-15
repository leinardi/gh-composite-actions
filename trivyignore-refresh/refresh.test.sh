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
# Tests for refresh.sh and refresh.py. Plain bash: a stub trivy copies, for each reference it is
# asked to scan, the report saved under that reference's name; a stub gh answers the REST calls
# from files in the scratch directory and records each call in $work/calls. git runs for real, in a
# scratch repository.
#
# Run: bash trivyignore-refresh/refresh.test.sh

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="${here}/refresh.sh"
fixtures="${here}/fixtures"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

cat >"${work}/trivy" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
leaked="$(compgen -e | grep '^TRIVY_' | grep -Ev '^TRIVY_(USERNAME|PASSWORD|REGISTRY_TOKEN)$' || true)"
[[ -z "${leaked}" ]] || { echo "stub trivy: leaked ${leaked//$'\n'/ }" >&2; exit 99; }
[[ "$1" == image ]] || { echo "stub trivy: unexpected $1" >&2; exit 99; }
shift
output="" reference="" config=unset ignorefile=unset
while [[ $# -gt 0 ]]; do
	case "$1" in
	--output) output="$2"; shift 2 ;;
	--config) config="$2"; shift 2 ;;
	--ignorefile) ignorefile="$2"; shift 2 ;;
	--platform | --format | --scanners | --severity) shift 2 ;;
	--ignore-unfixed) shift ;;
	*) reference="$1"; shift ;;
	esac
done
[[ -z "${config}" && -z "${ignorefile}" ]] || { echo "stub trivy: config '${config}' ignorefile '${ignorefile}'" >&2; exit 99; }
report="${STUB_DIR}/reports/${reference}.json"
[[ -f "${report}" ]] || { echo "stub trivy: cannot scan ${reference}" >&2; exit 1; }
cp "${report}" "${output}"
STUB
cat >"${work}/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == api ]] || exit 99
shift
method=GET path="" jq_filter="" args=()
while [[ $# -gt 0 ]]; do
	case "$1" in
	-H) shift 2 ;;
	-X) method="$2"; shift 2 ;;
	--jq) jq_filter="$2"; shift 2 ;;
	-f | -F | --input) args+=("$1 $2"); shift 2 ;;
	*) path="$1"; shift ;;
	esac
done
echo "${method} ${path} ${args[*]:-}" >>"${STUB_DIR}/calls"
key="$(tr '/?&=:' '_____' <<<"${method} ${path}" | tr ' ' '_')"
answer="${STUB_DIR}/api/${key}"
[[ -f "${answer}" ]] || { echo "stub gh: no answer for ${method} ${path}" >&2; exit 1; }
if [[ -n "${jq_filter}" ]]; then jq -r "${jq_filter}" "${answer}"; else cat "${answer}"; fi
STUB
chmod +x "${work}/trivy" "${work}/gh"

failures=0
pass() { echo "ok - $1"; }
fail_case() {
	echo "not ok - $1" >&2
	failures=$((failures + 1))
}

# report NAME FINDING...: the Trivy report for image NAME; each FINDING is "id|target|pkgpath".
report() {
	local name="$1" finding first=true
	shift
	mkdir -p "${work}/reports"
	{
		echo '{"SchemaVersion": 2, "Results": ['
		for finding in "$@"; do
			IFS='|' read -r id target pkgpath <<<"${finding}"
			${first} || echo ','
			first=false
			printf '{"Target":"%s","Vulnerabilities":[{"VulnerabilityID":"%s","PkgName":"pkg","InstalledVersion":"1","PkgPath":"%s"}]}' \
				"${target}" "${id}" "${pkgpath}"
		done
		echo ']}'
	} >"${work}/reports/${name}.json"
}

# answer METHOD PATH JSON: the stub gh's reply to one call.
answer() {
	mkdir -p "${work}/api"
	printf '%s\n' "$3" >"${work}/api/$(tr '/?&=:' '_____' <<<"$1 $2" | tr ' ' '_')"
}

# repo FILE: a scratch git repository whose committed .trivyignore.yaml is FILE.
repo() {
	rm -rf "${work}/repo" "${work}/api" "${work}/calls"
	mkdir -p "${work}/repo"
	cp "$1" "${work}/repo/.trivyignore.yaml"
	git -C "${work}/repo" init -q
	git -C "${work}/repo" -c user.name=t -c user.email=t@t add .trivyignore.yaml
	git -C "${work}/repo" -c user.name=t -c user.email=t@t commit -qm init
}

# run MODE [VAR=VALUE...]: runs refresh.sh in the scratch repository; leaves status, out, outputs.
run() {
	local mode="$1"
	shift
	status=0
	rm -f "${work}/outputs" "${work}/calls"
	: >"${work}/outputs"
	out="$(cd "${work}/repo" && env STUB_DIR="${work}" TRIVY="${work}/trivy" GH="${work}/gh" \
		TODAY=2026-12-15 RUNNER_TEMP="${work}/tmp" GITHUB_OUTPUT="${work}/outputs" IMAGES=image \
		DRY_RUN=true GH_TOKEN=token REPOSITORY=acme/app BASE_BRANCH=main TRIVY_SEVERITY=LOW "$@" \
		bash "${script}" "${mode}" 2>&1)" || status=$?
	refreshed="${work}/tmp/trivyignore-refresh/refreshed.yaml"
}

expect() {
	local name="$1" want_status="$2" want_text="$3"
	if [[ "${status}" -ne "${want_status}" ]]; then
		fail_case "${name}: exit ${status}, want ${want_status}: ${out}"
	elif ! grep -qF -- "${want_text}" <<<"${out}$(cat "${work}/outputs")"; then
		fail_case "${name}: want '${want_text}' in: ${out}"
	else
		pass "${name}"
	fi
}

# expect_file NAME WANT: the refreshed file must be exactly WANT.
expect_file() {
	if [[ ! -f "${refreshed}" ]]; then
		fail_case "$1: no refreshed file: ${out}"
	elif ! diff -u <(printf '%s\n' "$2") "${refreshed}" >"${work}/diff"; then
		fail_case "$1: refreshed file differs: $(cat "${work}/diff")"
	else
		pass "$1 (file)"
	fi
}

cat >"${work}/basic.yaml" <<'YAML'
# Header comment.
vulnerabilities:
  - id: CVE-1
    paths:
      - usr/bin/a
      - usr/bin/b
    statement: &why >-
      Upstream's binary,
      folded.
    expired_at: 2026-12-20
  # About CVE-2.
  - id: CVE-2
    paths: &shared
      - usr/bin/c
    statement: *why
    expired_at: "2026-12-20"
  - id: CVE-3
    paths: *shared
    statement: *why
    expired_at: 2027-03-01
YAML

# check
repo "${work}/basic.yaml"
run check
expect "check counts the due entries" 0 "due=2"
run check TODAY=2026-11-01
expect "check with nothing due" 0 "result=none"
printf 'vulnerabilities:\n  - id: CVE-9\n    expired_at: 2026-02-30\n' >"${work}/bad.yaml"
repo "${work}/bad.yaml"
run check
expect "check refuses an impossible date" 1 "is not a YYYY-MM-DD date"
printf 'vulnerabilities:\n  - id: CVE-9\n' >"${work}/bad.yaml"
repo "${work}/bad.yaml"
run check
expect "check refuses a missing expired_at" 1 "not a YYYY-MM-DD date"
printf 'vulnerabilities: [{id: CVE-9}]\n' >"${work}/bad.yaml"
repo "${work}/bad.yaml"
run check
expect "check refuses flow YAML" 1 "is not a block sequence"
repo "${fixtures}/gotilert.yaml"
run check
expect "check reads an empty list" 0 "due=0"
for fixture in swarm-rootless-docker herdquay; do
	repo "${fixtures}/${fixture}.yaml"
	run check TODAY=2028-01-01
	expect "check reads the ${fixture} file" 0 "due="
done

# inputs
repo "${work}/basic.yaml"
run run EXTEND_DAYS=14
expect "an extension inside the window plus a week is refused" 2 "at least WINDOW_DAYS"
run run IMAGES=""
expect "no image is refused" 2 "IMAGES names no image"
run run IMAGES="image linux/amd64 extra"
expect "a malformed image line is refused" 2 "is not 'reference [platform]'"
run run DRY_RUN=false GH_TOKEN=""
expect "a publish without a token is refused" 2 "GH_TOKEN is empty"
run run SEVERITY=""
expect "an empty severity is refused" 2 "SEVERITY ''"

# the refresh
report image "CVE-1|usr/bin/a|" "CVE-3|usr/bin/c|" "CVE-7|usr/bin/z|"
repo "${work}/basic.yaml"
run run
expect "a dry run refreshes" 0 "result=dry-run"
expect_file "drop, trim, move the anchor, extend" '# Header comment.
vulnerabilities:
  - id: CVE-1
    paths:
      - usr/bin/a
    statement: &why >-
      Upstream'"'"'s binary,
      folded.
    expired_at: 2027-01-14
  - id: CVE-3
    paths: &shared
      - usr/bin/c
    statement: *why
    expired_at: 2027-03-01'
expect "the summary lists what was dropped" 0 "- \`CVE-2\`"
expect "the summary lists what no entry covers" 0 "CVE-7 pkg@1 usr/bin/z"

report image "CVE-1|usr/bin/elsewhere|" "CVE-3|usr/bin/c|"
run run
expect_file "an id found at none of its paths is kept whole" '# Header comment.
vulnerabilities:
  - id: CVE-1
    paths:
      - usr/bin/a
      - usr/bin/b
    statement: &why >-
      Upstream'"'"'s binary,
      folded.
    expired_at: 2027-01-14
  - id: CVE-3
    paths: &shared
      - usr/bin/c
    statement: *why
    expired_at: 2027-03-01'

report image "CVE-1|opt/x/package.json|opt/node/undici/package.json"
printf 'vulnerabilities:\n  - id: CVE-1\n    paths:\n      - opt/node/*/package.json\n      - usr/bin/gone\n    statement: s\n    expired_at: 2026-12-01\n' >"${work}/glob.yaml"
repo "${work}/glob.yaml"
run run
expect_file "a glob matches the package path" 'vulnerabilities:
  - id: CVE-1
    paths:
      - opt/node/*/package.json
    statement: s
    expired_at: 2027-01-14'

report image
repo "${work}/basic.yaml"
run run
expect_file "every entry gone leaves an empty list" '# Header comment.
vulnerabilities: []'

printf 'vulnerabilities: []\nsecrets:\n  - id: aws-key\n    expired_at: 2026-12-16\n' >"${work}/secret.yaml"
repo "${work}/secret.yaml"
run run
expect "a due entry no scan can verify fails" 1 "outside vulnerabilities"

repo "${work}/basic.yaml"
run run IMAGES=missing
expect "a failed scan fails" 1 "Trivy could not scan missing"

# the pull request
report image "CVE-1|usr/bin/a|"
repo "${work}/basic.yaml"
answer GET "repos/acme/app/pulls?state=open&head=acme:trivyignore-refresh&base=main" '[]'
answer POST "repos/acme/app/git/refs" '{}'
answer PUT "repos/acme/app/contents/.trivyignore.yaml" '{}'
answer POST "repos/acme/app/pulls" '{"number": 7}'
run run DRY_RUN=false
expect "a pull request is opened" 0 "result=opened"
expect "its number is an output" 0 "pr-number=7"
if grep -q "^PATCH" "${work}/calls" || ! grep -q "^POST repos/acme/app/git/refs -f ref=refs/heads/trivyignore-refresh -f sha=$(git -C "${work}/repo" rev-parse HEAD)" "${work}/calls"; then
	fail_case "the branch is created at HEAD: $(cat "${work}/calls")"
else
	pass "the branch is created at HEAD"
fi
put="${work}/tmp/trivyignore-refresh/put.json"
if [[ "$(jq -r .content "${put}" | base64 -d)" == "$(cat "${refreshed}")" &&
	"$(jq -r .sha "${put}")" == "$(git -C "${work}/repo" rev-parse HEAD:.trivyignore.yaml)" ]]; then
	pass "the commit carries the refreshed file over HEAD's blob"
else
	fail_case "the commit's content or sha is wrong: $(cat "${put}")"
fi

answer GET "repos/acme/app/pulls?state=open&head=acme:trivyignore-refresh&base=main" '[{"number": 7}]'
answer GET "repos/acme/app/pulls/7/commits?per_page=100" '[{"commit": {"message": "chore(trivy): refresh the expiring Trivy exceptions"}}]'
answer GET "repos/acme/app/contents/.trivyignore.yaml?ref=trivyignore-refresh" "{\"sha\": \"$(git -C "${work}/repo" hash-object "${refreshed}")\"}"
run run DRY_RUN=false
expect "an open pull request with this file is left" 0 "result=up-to-date"

answer GET "repos/acme/app/contents/.trivyignore.yaml?ref=trivyignore-refresh" '{"sha": "0000"}'
answer GET "repos/acme/app/git/ref/heads/trivyignore-refresh" '{}'
answer PATCH "repos/acme/app/git/refs/heads/trivyignore-refresh" '{}'
answer PATCH "repos/acme/app/pulls/7" '{}'
run run DRY_RUN=false
expect "an open pull request with an older file is updated" 0 "result=updated"
if grep -q "^PATCH repos/acme/app/git/refs/heads/trivyignore-refresh -f sha=.* -F force=true" "${work}/calls"; then
	pass "the branch is reset"
else
	fail_case "the branch is reset: $(cat "${work}/calls")"
fi

answer GET "repos/acme/app/pulls/7/commits?per_page=100" '[{"commit": {"message": "chore(trivy): refresh the expiring Trivy exceptions"}}, {"commit": {"message": "fix the statement"}}]'
run run DRY_RUN=false
expect "an open pull request with someone else's commit is left alone" 0 "result=left-alone"
if grep -qE "^(PATCH|PUT|POST)" "${work}/calls"; then
	fail_case "nothing is written to a pull request someone else pushed to: $(cat "${work}/calls")"
else
	pass "nothing is written to a pull request someone else pushed to"
fi

answer GET "repos/acme/app/pulls?state=open&head=acme:trivyignore-refresh&base=main" '{"message": "Bad credentials"}'
run run DRY_RUN=false
expect "an unreadable pull request list fails" 1 "is not a JSON list"

if ((failures > 0)); then
	echo "${failures} trivyignore-refresh test(s) failed." >&2
	exit 1
fi
echo "All trivyignore-refresh tests passed."
