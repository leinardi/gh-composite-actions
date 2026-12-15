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
	-F)
		[[ $2 != body=@* ]] || cp "${2#body=@}" "${STUB_DIR}/last-body"
		args+=("$1 $2")
		shift 2
		;;
	-f | --input) args+=("$1 $2"); shift 2 ;;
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

# report NAME FINDING...: the Trivy report for image NAME; each FINDING is
# "id|target|pkgpath[|purl]".
report() {
	local name="$1" finding first=true
	shift
	mkdir -p "${work}/reports"
	{
		echo '{"SchemaVersion": 2, "Results": ['
		for finding in "$@"; do
			IFS='|' read -r id target pkgpath purl <<<"${finding}"
			${first} || echo ','
			first=false
			printf '{"Target":"%s","Vulnerabilities":[{"VulnerabilityID":"%s","PkgName":"pkg","InstalledVersion":"1","PkgPath":"%s","PkgIdentifier":{"PURL":"%s"}}]}' \
				"${target}" "${id}" "${pkgpath}" "${purl:-}"
		done
		echo ']}'
	} >"${work}/reports/${name}.json"
}

# answer METHOD PATH JSON: the stub gh's reply to one call.
answer() {
	mkdir -p "${work}/api"
	printf '%s\n' "$3" >"${work}/api/$(tr '/?&=:' '_____' <<<"$1 $2" | tr ' ' '_')"
}

# scratch_git ARG...: git in the scratch repository, with none of the developer's configuration,
# hooks or signing.
scratch_git() {
	GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "${work}/repo" -c user.name=t \
		-c user.email=t@t -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"
}

# repo FILE: a scratch git repository whose committed .trivyignore.yaml is FILE.
repo() {
	rm -rf "${work}/repo" "${work}/api" "${work}/calls"
	mkdir -p "${work}/repo"
	cp "$1" "${work}/repo/.trivyignore.yaml"
	scratch_git init -q
	scratch_git add .trivyignore.yaml
	scratch_git commit -qm init
}

# run MODE [VAR=VALUE...]: runs refresh.sh in the scratch repository, after its check step when
# MODE is run, as the action does; leaves status, out, outputs.
run() {
	local mode="$1"
	shift
	status=0
	rm -rf "${work}/outputs" "${work}/calls" "${work}/tmp"
	mkdir -p "${work}/tmp"
	: >"${work}/outputs"
	if [[ ${mode} == run ]]; then
		invoke check "$@" >/dev/null 2>&1 || true
		rm -f "${work}/calls"
	fi
	out="$(invoke "${mode}" "$@" 2>&1)" || status=$?
	refreshed="${work}/tmp/trivyignore-refresh/refreshed.yaml"
}

invoke() {
	local mode="$1"
	shift
	(cd "${work}/repo" && env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 STUB_DIR="${work}" \
		GITHUB_WORKSPACE="${work}/repo" \
		TRIVY="${work}/trivy" GH="${work}/gh" TODAY=2026-12-15 RUNNER_TEMP="${work}/tmp" \
		GITHUB_OUTPUT="${work}/outputs" IMAGES=image DRY_RUN=true GH_TOKEN=token REPOSITORY=acme/app \
		BASE_BRANCH=main TRIVY_SEVERITY=LOW "$@" bash "${script}" "${mode}")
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

run run WINDOW_DAYS=010 EXTEND_DAYS=15
expect "day counts are decimal" 2 "must be at least WINDOW_DAYS (10)"
run run WINDOW_DAYS=9223372036854775818
expect "a day count too long to be safe is refused" 2 "is not a whole number up to 3650"
run validate WINDOW_DAYS=0010 EXTEND_DAYS=0017
expect "leading zeros stay valid" 0 "The inputs are valid."
run validate IMAGES=""
expect "validate refuses what run would" 2 "IMAGES names no image"
run validate
expect "validate passes good inputs" 0 "The inputs are valid."
mkdir "${work}/repo/trivy"
run validate
expect "validate refuses a trivy/ directory setup-trivy would replace" 2 "setup-trivy would replace it"
rmdir "${work}/repo/trivy"
for bad in 'vulnerabilities:\n  unexpected: value\n' \
	'vulnerabilities:\n  - id: "CVE-\\x31"\n    expired_at: 2027-01-01\n' \
	'vulnerabilities:\n  - id: CVE-1\n    expired_at: |-\n      2026-12-20\n' \
	'vulnerabilities:\n  - id: CVE-1\n    statement: a: b\n    expired_at: 2027-01-01\n' \
	'vulnerabilities:\n  - id: CVE-1\n    purls: pkg:golang/x@10\n    expired_at: 2027-01-01\n' \
	'vulnerabilities:\n  - id: CVE-1\n    statement: &p usr/bin/a\n    expired_at: 2027-01-01\n  - id: CVE-2\n    paths: *p\n    expired_at: 2027-01-01\n' \
	'vulnerabilities:\n  - id: CVE-1\n    statement: &p pkg:golang/x@1\n    expired_at: 2027-01-01\n  - id: CVE-2\n    purls: *p\n    expired_at: 2027-01-01\n' \
	'vulnerabilities:\n  - id: CVE-1\n    paths: ""\n    expired_at: 2027-01-01\n' \
	'vulnerabilities:\n  - id: CVE-1\n    purls:\n    expired_at: 2027-01-01\n'; do
	printf '%b' "${bad}" >"${work}/bad.yaml"
	repo "${work}/bad.yaml"
	run check
	expect "check refuses $(head -c 60 <<<"${bad}")" 1 "Nothing was changed"
done
printf "vulnerabilities:\n  - id: 'CVE-''1'\n    expired_at: 2027-06-01\n" >"${work}/quote.yaml"
repo "${work}/quote.yaml"
run check
expect "a single-quoted scalar with a doubled quote reads" 0 "due=0"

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

report image "CVE-1|usr/a|" "CVE-1|usr/bin/b|" "CVE-1|usr/bin/c|"
printf 'vulnerabilities:\n  - id: CVE-1\n    paths:\n      - usr/**/a\n      - usr/bin/b\n      - usr/bin/gone\n      - opt/*/none\n    statement: s\n    expired_at: 2026-12-01\n' >"${work}/glob.yaml"
repo "${work}/glob.yaml"
run run
expect_file "** matches no segment, and globs are never trimmed" 'vulnerabilities:
  - id: CVE-1
    paths:
      - usr/**/a
      - usr/bin/b
      - opt/*/none
    statement: s
    expired_at: 2027-01-14'
expect "a finding outside the entry's paths is uncovered" 0 "CVE-1 pkg@1 usr/bin/c"

printf 'vulnerabilities:\n  - id: CVE-1\n    statement: &until "2027-01-01"\n    expired_at: 2026-12-20\n  - id: CVE-2\n    statement: s\n    expired_at: *until\n' >"${work}/key.yaml"
report image "CVE-2|x|"
repo "${work}/key.yaml"
run run
expect_file "a moved anchor keeps the alias's key" 'vulnerabilities:
  - id: CVE-2
    statement: s
    expired_at: &until "2027-01-01"'

printf 'vulnerabilities:\n  - id: CVE-1\n    paths:\n      - usr/bin/a\n    purls:\n      - pkg:golang/x@1\n    statement: s\n    expired_at: &d2026-12-20 2026-12-20\n' >"${work}/purl.yaml"
report image "CVE-1|usr/bin/a||pkg:golang/y@1"
repo "${work}/purl.yaml"
run run
expect "a finding whose path matches but purl does not is uncovered" 0 "Not covered by any entry"
expect_file "an entry whose purls match no finding is dropped" 'vulnerabilities: []'
report image "CVE-1|usr/bin/a||pkg:golang/x@1"
run run
expect_file "the expiry value changes, not a date in the anchor's name" 'vulnerabilities:
  - id: CVE-1
    paths:
      - usr/bin/a
    purls:
      - pkg:golang/x@1
    statement: s
    expired_at: &d2026-12-20 2027-01-14'
report image "CVE-1|usr/bin/a||pkg:golang/x@1"
run run
expect "a finding matching both path and purl refreshes" 0 "result=dry-run"
if [[ ${status} -ne 0 ]] || grep -qF "Not covered by any entry" <<<"${out}"; then
	fail_case "a finding matching both path and purl is covered: ${out}"
else
	pass "a finding matching both path and purl is covered"
fi

printf "vulnerabilities:\n  - id: CVE-1\n    paths:\n      - 'usr\\\\/bin'\n    statement: s\n    expired_at: 2026-12-20\n  - id: CVE-2\n    paths:\n      - usr/**/\n    statement: s\n    expired_at: 2026-12-20\n" >"${work}/escape.yaml"
report image "CVE-1|usr/bin|" "CVE-2|usr|"
repo "${work}/escape.yaml"
run run
expect "an escaped slash and a trailing /**/ match as Trivy's" 0 "result=dry-run"
if grep -qF "Not covered by any entry" <<<"${out}"; then
	fail_case "an escaped slash and a trailing /**/ cover their findings: ${out}"
else
	pass "an escaped slash and a trailing /**/ cover their findings"
fi

printf 'vulnerabilities:\n  - id: CVE-1\n    statement: s\n    expired_at: &d 2026-12-20\n  - id: CVE-2\n    statement: *d\n    expired_at: 2027-06-01\n' >"${work}/shared.yaml"
report image "CVE-1|x|" "CVE-2|x|"
repo "${work}/shared.yaml"
run run
expect "an expiry shared through an anchor is refused" 1 "the expiry is shared through"

printf 'vulnerabilities:\n  - id: CVE-1\n    paths:\n      - usr/bin/a\n    statement: s\n    expired_at: 2026-12-20\n  - id: CVE-1\n    paths:\n      - usr/bin/b\n    statement: s\n    expired_at: 2027-06-01\n' >"${work}/twice.yaml"
report image "CVE-1|usr/bin/a|" "CVE-1|usr/bin/b|"
repo "${work}/twice.yaml"
run run
expect_file "only the due one of two entries with one id is extended" 'vulnerabilities:
  - id: CVE-1
    paths:
      - usr/bin/a
    statement: s
    expired_at: 2027-01-14
  - id: CVE-1
    paths:
      - usr/bin/b
    statement: s
    expired_at: 2027-06-01'

printf 'vulnerabilities:\n  - id: CVE-1\n    purls:\n      - pkg:golang/x\n    statement: s\n    expired_at: 2026-12-20\n' >"${work}/purlany.yaml"
report image "CVE-1|usr/bin/a||pkg:golang/x@1"
repo "${work}/purlany.yaml"
run run
expect_file "a purl without a version matches every version" 'vulnerabilities:
  - id: CVE-1
    purls:
      - pkg:golang/x
    statement: s
    expired_at: 2027-01-14'
report image "CVE-1|usr/bin/a||pkg:golang/xy@1"
run run
expect_file "a purl of another package does not match" 'vulnerabilities: []'
printf 'vulnerabilities:\n  - id: CVE-1\n    purls:\n      - pkg:npm/@babel/core\n    statement: s\n    expired_at: 2026-12-20\n' >"${work}/scoped.yaml"
report image "CVE-1|x||pkg:npm/%40babel/core@7.0.0"
repo "${work}/scoped.yaml"
run run
expect_file "a scoped npm purl matches its encoded, versioned finding" 'vulnerabilities:
  - id: CVE-1
    purls:
      - pkg:npm/@babel/core
    statement: s
    expired_at: 2027-01-14'
printf 'vulnerabilities:\n  - id: CVE-1\n    purls:\n      - pkg:pypi/Django_Utils\n    statement: s\n    expired_at: 2026-12-20\n' >"${work}/pypi.yaml"
report image "CVE-1|x||pkg:pypi/django-utils@4.2"
repo "${work}/pypi.yaml"
run run
expect_file "a pypi purl matches without case, _ and - alike" 'vulnerabilities:
  - id: CVE-1
    purls:
      - pkg:pypi/Django_Utils
    statement: s
    expired_at: 2027-01-14'
printf 'vulnerabilities:\n  - id: CVE-1\n    purls:\n      - pkg:golang/x?arch=amd64&ARCH=arm64\n    statement: s\n    expired_at: 2026-12-20\n' >"${work}/qual.yaml"
repo "${work}/qual.yaml"
run check
expect "a qualifier given twice in a purl is refused when the file is read" 1 "twice in pkg:golang/x"
printf 'vulnerabilities:\n  - id: CVE-1\n    purls:\n      - pkg:maven/org.example/Widget\n    statement: s\n    expired_at: 2026-12-20\n' >"${work}/maven.yaml"
report image "CVE-1|x||pkg:maven/org.example/widget@1"
repo "${work}/maven.yaml"
run run
expect "a loose purl match keeps the entry" 0 "Extended to 2027-01-14"
expect "but its finding is still listed as uncovered" 0 "Not covered by any entry"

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
answer GET "repos/acme/app" '{"default_branch": "main"}'
answer GET "repos/acme/app/pulls?state=open&head=acme:trivyignore-refresh&per_page=100" '[]'
answer POST "repos/acme/app/git/refs" '{}'
answer PUT "repos/acme/app/contents/.trivyignore.yaml" '{}'
answer POST "repos/acme/app/pulls" '{"number": 7}'
run run DRY_RUN=false
expect "a pull request is opened" 0 "result=opened"
expect "its number is an output" 0 "pr-number=7"
if grep -q "^PATCH" "${work}/calls" || ! grep -q "^POST repos/acme/app/git/refs -f ref=refs/heads/trivyignore-refresh -f sha=$(scratch_git rev-parse HEAD)" "${work}/calls"; then
	fail_case "the branch is created at HEAD: $(cat "${work}/calls")"
else
	pass "the branch is created at HEAD"
fi
put="${work}/tmp/trivyignore-refresh/put.json"
new_blob="$(scratch_git hash-object "${refreshed}")"
if [[ "$(jq -r .content "${put}" | base64 -d)" == "$(cat "${refreshed}")" &&
	"$(jq -r .sha "${put}")" == "$(scratch_git rev-parse HEAD:.trivyignore.yaml)" &&
	"$(jq -r .message "${put}")" == *$'\n\nTrivyignore-Refresh-Blob: '"${new_blob}" ]]; then
	pass "the commit carries the refreshed file over HEAD's blob, with its trailer"
else
	fail_case "the commit's content, sha or trailer is wrong: $(cat "${put}")"
fi

answer GET "repos/acme/app/git/ref/heads/trivyignore-refresh" '{}'
answer PATCH "repos/acme/app/git/refs/heads/trivyignore-refresh" '{}'
run run DRY_RUN=false
if grep -q "^PATCH repos/acme/app/git/refs/heads/trivyignore-refresh -f sha=.* -F force=true" "${work}/calls"; then
	pass "a branch with no open pull request is reset"
else
	fail_case "a branch with no open pull request is reset: $(cat "${work}/calls")"
fi

own="1111111111111111111111111111111111111111"
answer GET "repos/acme/app/pulls?state=open&head=acme:trivyignore-refresh&per_page=100" '[{"number": 7, "base": {"ref": "main"}, "body": "Reviewer note.\n\n<!-- trivyignore-refresh:start -->\nold account\n<!-- trivyignore-refresh:end -->\n\nAnother note."}]'
answer GET "repos/acme/app/pulls/7/commits?per_page=100" "[{\"commit\": {\"message\": \"chore: x\\n\\nTrivyignore-Refresh-Blob: ${new_blob}\"}}]"
answer GET "repos/acme/app/contents/.trivyignore.yaml?ref=trivyignore-refresh" "{\"sha\": \"${new_blob}\"}"
answer PATCH "repos/acme/app/pulls/7" '{}'
run run DRY_RUN=false
expect "an open pull request with this file is left" 0 "result=up-to-date"
if grep -q "^PATCH repos/acme/app/pulls/7" "${work}/calls" && ! grep -qE "^(PUT|POST)" "${work}/calls" &&
	grep -q "^Reviewer note.$" "${work}/last-body" && grep -q "^Another note.$" "${work}/last-body" &&
	grep -q "^Entries due" "${work}/last-body" && ! grep -q "old account" "${work}/last-body"; then
	pass "its generated section is refreshed, notes kept, with no new commit"
else
	fail_case "its generated section is refreshed, notes kept, with no new commit: $(cat "${work}/calls" "${work}/last-body")"
fi
cp "${work}/last-body" "${work}/refreshed-body"
answer GET "repos/acme/app/pulls?state=open&head=acme:trivyignore-refresh&per_page=100" "$(jq -n --rawfile body "${work}/refreshed-body" '[{number: 7, base: {ref: "main"}, body: $body}]')"
run run DRY_RUN=false
expect "an up-to-date pull request and description succeed" 0 "result=up-to-date"
if [[ ${status} -ne 0 ]] || grep -qE "^(PATCH|PUT|POST)" "${work}/calls"; then
	fail_case "an up-to-date description is not written again: $(cat "${work}/calls")"
else
	pass "an up-to-date description is not written again"
fi
answer GET "repos/acme/app/pulls?state=open&head=acme:trivyignore-refresh&per_page=100" '[{"number": 7, "base": {"ref": "main"}, "body": "Quoted: <!-- trivyignore-refresh:start --> x <!-- trivyignore-refresh:end -->\n<!-- trivyignore-refresh:start -->\nold\n<!-- trivyignore-refresh:end -->"}]'
answer PATCH "repos/acme/app/pulls/7" '{}'
run run DRY_RUN=false
if grep -q "^Quoted: <!-- trivyignore-refresh:start --> x <!-- trivyignore-refresh:end -->$" "${work}/last-body" &&
	! grep -qx "old" "${work}/last-body"; then
	pass "markers quoted inline are a reviewer's text"
else
	fail_case "markers quoted inline are a reviewer's text: $(cat "${work}/last-body")"
fi
answer GET "repos/acme/app/pulls?state=open&head=acme:trivyignore-refresh&per_page=100" '[{"number": 7, "base": {"ref": "main"}, "body": "<!-- trivyignore-refresh:start -->\n<!-- trivyignore-refresh:start -->\nx\n<!-- trivyignore-refresh:end -->"}]'
run run DRY_RUN=false
expect "duplicate markers are refused" 1 "markers more than once or out of order"
if grep -qE "^(PATCH|POST) repos/acme/app/pulls" "${work}/calls"; then
	fail_case "a refused description is not sent: $(cat "${work}/calls")"
else
	pass "a refused description is not sent"
fi
cat >"${work}/python" <<'STUB'
#!/usr/bin/env bash
# python3, except that composing a description answers neither changed nor unchanged.
if [[ $2 == body ]]; then
	cat >/dev/null
	echo "maybe"
	exit 0
fi
exec python3 "$@"
STUB
chmod +x "${work}/python"
run run DRY_RUN=false PYTHON="${work}/python"
expect "an unexpected answer from composing the description fails" 1 "not changed or unchanged"
if grep -qE "^(PATCH|POST) repos/acme/app/pulls" "${work}/calls"; then
	fail_case "an uncertain description is not sent: $(cat "${work}/calls")"
else
	pass "an uncertain description is not sent"
fi
answer GET "repos/acme/app/pulls?state=open&head=acme:trivyignore-refresh&per_page=100" '[{"number": 7, "base": {"ref": "main"}}]'

answer GET "repos/acme/app/pulls/7/commits?per_page=100" "[{\"commit\": {\"message\": \"chore: x\\n\\nTrivyignore-Refresh-Blob: ${own}\"}}]"
answer GET "repos/acme/app/contents/.trivyignore.yaml?ref=trivyignore-refresh" "{\"sha\": \"${own}\"}"
answer PATCH "repos/acme/app/pulls/7" '{}'
run run DRY_RUN=false
expect "its own open pull request with an older file is updated" 0 "result=updated"
if grep -q "^PATCH repos/acme/app/git/refs" "${work}/calls" || [[ "$(jq -r .sha "${put}")" != "${own}" ]]; then
	fail_case "the update is a commit on top, conditional on the file read: $(cat "${work}/calls")"
else
	pass "the update is a commit on top, conditional on the file read"
fi

expect_left_alone() {
	run run DRY_RUN=false
	expect "$1" 0 "result=left-alone"
	if grep -qE "^(PATCH|PUT|POST)" "${work}/calls"; then
		fail_case "$1: something was written: $(cat "${work}/calls")"
	else
		pass "$1: nothing written"
	fi
}
answer GET "repos/acme/app/pulls/7/commits?per_page=100" "[{\"commit\": {\"message\": \"chore: x\\n\\nTrivyignore-Refresh-Blob: ${own}\"}}, {\"commit\": {\"message\": \"fix the statement\"}}]"
expect_left_alone "an open pull request with someone else's commit is left alone"
answer GET "repos/acme/app/pulls/7/commits?per_page=100" "[{\"commit\": {\"message\": \"chore: x\\n\\nTrivyignore-Refresh-Blob: ${own}\"}}]"
answer GET "repos/acme/app/contents/.trivyignore.yaml?ref=trivyignore-refresh" '{"sha": "2222222222222222222222222222222222222222"}'
expect_left_alone "an amended file under this action's commit message is left alone"
answer GET "repos/acme/app/contents/.trivyignore.yaml?ref=trivyignore-refresh" "{\"sha\": \"${own}\"}"
answer GET "repos/acme/app/pulls?state=open&head=acme:trivyignore-refresh&per_page=100" '[{"number": 7, "base": {"ref": "release"}}]'
expect_left_alone "an open pull request to another base is left alone"
answer GET "repos/acme/app/pulls?state=open&head=acme:trivyignore-refresh&per_page=100" '[{"number": 7, "base": {"ref": "main"}}, {"number": 8, "base": {"ref": "main"}}]'
expect_left_alone "two open pull requests from the branch are left alone"

run run DRY_RUN=false BRANCH=main
expect "the base branch is refused as the pull request's branch" 1 "is the base or the default branch"
run run DRY_RUN=false BASE_BRANCH=release BRANCH=main
expect "the default branch is refused as the pull request's branch" 1 "is the base or the default branch"

printf '# changed\n' >>"${work}/repo/.trivyignore.yaml"
run run DRY_RUN=false
expect "a checkout that differs from HEAD is refused" 1 "differs from HEAD's"
repo "${work}/basic.yaml"

answer GET "repos/acme/app" '{"default_branch": "main"}'
answer GET "repos/acme/app/pulls?state=open&head=acme:trivyignore-refresh&per_page=100" '{"message": "Bad credentials"}'
run run DRY_RUN=false
expect "an unreadable pull request list fails" 1 "is not a JSON list"

if ((failures > 0)); then
	echo "${failures} trivyignore-refresh test(s) failed." >&2
	exit 1
fi
echo "All trivyignore-refresh tests passed."
