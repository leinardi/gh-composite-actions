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
# Tests for ci-changes.sh, on scratch repositories whose HEAD is a merge commit, as GitHub builds
# one for a pull request. Plain bash, real git, no network.
#
# Run: bash ci-changes/ci-changes.test.sh

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="${here}/ci-changes.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# Nothing of the machine's git configuration or of a surrounding repository reaches the cases.
unset "${!GIT_@}"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

rules=.github/ci-changes.rules
passed=0
failed=0

report() {
	if [[ "$2" == ok ]]; then
		passed=$((passed + 1))
	else
		failed=$((failed + 1))
		echo "FAIL: $1: $2" >&2
		sed 's/^/    /' "${work}/log" >&2
	fi
}

default_rules() {
	cat <<'RULES'
# The dependency inputs first.
code,deps,heavy  Cargo.lock
code,deps,heavy  */Cargo.toml

none             docs/*
none             *.md
code             web/*
code,heavy       src/*
code,heavy       a dir/with space
RULES
}

# base [RULES]: a scratch repository with a base commit on main, on a new branch "pull".
base() {
	repo="$(mktemp -d "${work}/repo.XXXXXX")"
	cd "${repo}"
	git init -q -b main
	mkdir -p .github docs src web crate
	echo base >docs/a.md
	echo base >src/lib.rs
	echo base >web/app.ts
	echo base >crate/Cargo.toml
	if [[ $# -gt 0 ]]; then
		[[ -z "$1" ]] || printf '%s' "$1" >"${rules}"
	else
		default_rules >"${rules}"
	fi
	git add -A
	git commit -q -m base
	git switch -q -c pull
}

# Commits the working tree as the pull request, and merges it as GitHub does.
merge() {
	git add -A
	git commit -q --allow-empty -m pull
	head="$(git rev-parse HEAD)"
	git switch -q main
	git merge -q --no-ff -m merge pull
}

# run EVENT: the script in the current directory; its output in ${work}/out, its log in ${work}/log.
run() {
	: >"${work}/out"
	EVENT="$1" PR_HEAD="${head-}" RULES_FILE="${rules_file-${rules}}" GITHUB_OUTPUT="${work}/out" \
		"${script}" >"${work}/log" 2>&1
}

# expect NAME EVENT CODE DEPS HEAVY [REASON]: exactly those outputs, with a warning that gives REASON,
# or with no workflow command at all.
expect() {
	local verdict=ok status=0
	run "$2" || status=$?
	if [[ ${status} -ne 0 ]]; then
		verdict="exit ${status}"
	elif [[ "$(cat "${work}/out")" != "code=$3"$'\n'"deps=$4"$'\n'"heavy=$5" ]]; then
		verdict="wrote $(tr '\n' ' ' <"${work}/out")"
	elif [[ -n "${6:-}" ]] && ! grep '^::warning' "${work}/log" | grep -qF -- "$6"; then
		verdict="no warning with '$6'"
	elif [[ -z "${6:-}" ]] && grep -q '^::' "${work}/log"; then
		verdict="an unexpected workflow command"
	fi
	report "$1" "${verdict}"
}

# everything NAME REASON: every output true, for that reason.
everything() {
	expect "$1" pull_request true true true "$2"
}

# --- what a pull request changes ----------------------------------------------------------------

base
echo new >docs/a.md
echo new >README.md
merge
expect "documentation only" pull_request false false false

base
echo new >docs/a.md
echo new >src/lib.rs
merge
expect "documentation and a source file" pull_request true false true

base
echo new >web/app.ts
merge
expect "a path that needs code but nothing heavy" pull_request true false false

base
echo new >Cargo.lock
merge
expect "a dependency input" pull_request true true true

base
echo new >crate/Cargo.toml
merge
expect "a star matches directories too" pull_request true true true

base
git mv src/lib.rs docs/lib.rs
merge
expect "a source file moved into docs/ counts by its old name" pull_request true false true

base
git rm -q docs/a.md
merge
expect "a deleted document" pull_request false false false

base
printf 'x' >$'docs/a b\nsrc.rs'
merge
expect "a path holding a newline stays one path" pull_request false false false

base
printf 'x' >$'docs/caf\xe9'
merge
expect "a path that is not valid UTF-8" pull_request false false false

base
mkdir "a dir"
echo new >"a dir/with space"
merge
expect "a rule with spaces" pull_request true false true

base
mkdir unknown
echo new >unknown/file
echo new >docs/a.md
merge
everything "a path no rule matches" "matches no rule"

base
echo new >cargo.lock
merge
everything "rules are case-sensitive" "matches no rule"

base
mkdir '::warning::x'
echo new >'::warning::x/##[error]y'
merge
run pull_request || true
if grep -qE '^::warning::x|##\[' "${work}/log"; then
	report "an unknown path cannot write a workflow command" "it did"
else
	report "an unknown path cannot write a workflow command" ok
fi

base
printf 'x' >$'a\n##[error]y'
merge
run pull_request || true
if ! grep -qF 'error]y' "${work}/log" || grep -qF '##[' "${work}/log"; then
	report "nor can one that holds a line break" "it did, or was not named"
else
	report "nor can one that holds a line break" ok
fi

base
merge
everything "a merge commit that changes nothing" "changes no path"

# A submodule moved beside a document, in a repository that tells git to ignore submodules.
base
git switch -q main
printf '[submodule "sub"]\n\tpath = sub\n\turl = ./sub\n\tignore = all\n' >.gitmodules
git add .gitmodules
git update-index --add --cacheinfo "160000,$(git rev-parse HEAD),sub"
git commit -q -m submodule
moved="$(git rev-parse HEAD)"
git switch -q -C pull
echo new >docs/a.md
git add docs/a.md
git update-index --cacheinfo "160000,${moved},sub"
git commit -q -m pull
head="$(git rev-parse HEAD)"
git switch -q main
git merge -q --no-ff -m merge pull
everything "a submodule the repository ignores still counts" "matches no rule"

# The first match wins.
base $'none docs/private/*\ncode docs/*\ncode,deps Cargo.lock\ncode,heavy src/*\n'
mkdir docs/private
echo new >docs/private/x
merge
expect "the first matching rule decides" pull_request false false false

base $'none docs/*\ncode src/*\n'
echo new >docs/a.md
merge
expect "an output no rule names stays true" pull_request false true true

base $'none docs/*\ncode,deps,heavy src/*'
echo new >docs/a.md
merge
expect "a last line without a newline" pull_request false false false

base $'none docs/*\nnone *.md\ncode,deps,heavy src/*'
echo new >src/lib.rs
merge
expect "the last line counts without its newline" pull_request true true true

# --- the base's rules decide --------------------------------------------------------------------

base
echo 'none src/*' >"${rules}"
echo new >src/lib.rs
merge
everything "a pull request that changes the rules file" "the pull request changes"

base
git mv "${rules}" docs/rules
merge
everything "a pull request that moves the rules file away" "the pull request changes"

base ""
default_rules >"${rules}"
echo new >docs/a.md
merge
everything "a base without a rules file" "has no readable"

while IFS='|' read -r name reason content; do
	base "$(printf '%b' "${content}")"
	echo new >docs/a.md
	merge
	everything "a malformed rules file: ${name}" "${reason}"
done <<'CASES'
empty|has no rule|\x20
comments only|has no rule|# none docs/*\n
no glob|is not '<outputs> <glob>'|none docs/*\ncode\n
an unknown output|names an unknown output|none docs/*\nbuild src/*\n
none beside an output|names an unknown output|none,code docs/*\n
an empty output|names an unknown output|code,,deps src/*\nnone docs/*\n
an upper-case output|is not '<outputs> <glob>'|none docs/*\nCODE src/*\n
a glob of stars alone|matches every path|none docs/*\nnone **\n
a bracket expression|is not '<outputs> <glob>'|none docs/*\nnone [a-z]*\n
a question mark|is not '<outputs> <glob>'|none docs/*\nnone ?.md\n
an extended glob|is not '<outputs> <glob>'|none docs/*\nnone !(src)\n
a backslash|is not '<outputs> <glob>'|none docs/*\nnone docs\\\\*\n
a carriage return|is not '<outputs> <glob>'|none docs/*\r\n
a trailing space|is not '<outputs> <glob>'|none docs/* \n
CASES

# --- commits it cannot judge --------------------------------------------------------------------

base
echo new >docs/a.md
git add -A
git commit -q -m pull
head="$(git rev-parse HEAD)"
everything "HEAD is the pull request's head, not a merge commit" "not a merge commit"

base
echo new >docs/a.md
merge
head="$(git rev-parse main^1)"
everything "HEAD's second parent is another commit" "not the pull request's head"
head=""
everything "no pull request head" "head commit is not known"
head="refs/heads/pull"
everything "a pull request head that is no commit id" "head commit is not known"

base
echo new >docs/a.md
merge
git switch -q -c other main^1
echo other >docs/other.md
git add -A
git commit -q -m other
git switch -q main
tree="$(git rev-parse 'HEAD^{tree}')"
git reset -q --hard "$(git commit-tree -p main^1 -p pull -p other -m octopus "${tree}")"
everything "a merge commit with three parents" "not a merge commit"

base
echo new >docs/a.md
merge
rules_file=../outside
everything "a rules-file outside the repository" "not a plain repository path"
rules_file=""
everything "no rules-file" "not a plain repository path"
unset rules_file

cd "$(mktemp -d "${work}/none.XXXXXX")"
everything "no repository" "HEAD cannot be read"

# The checkout the action asks for is itself a shallow clone: it must be judged, not refused. file://
# because a clone of a plain path ignores --depth.
base
echo new >docs/a.md
merge
git clone -q --depth 2 --branch main "file://${repo}" "${repo}.two"
git clone -q --depth 1 --branch main "file://${repo}" "${repo}.one"
cd "${repo}.two"
[[ "$(git rev-parse --is-shallow-repository)" == true ]] || report "depth 2 is shallow" "it is not"
expect "a checkout of depth 2" pull_request false false false
cd "${repo}.one"
everything "a checkout of depth 1" "not a merge commit"

# A parent's commit is there, its tree is not.
cd "${repo}.two"
tree="$(git rev-parse 'HEAD^1^{tree}')"
mkdir "${work}/pack"
mv .git/objects/pack/* "${work}/pack/"
for pack in "${work}"/pack/*.pack; do git unpack-objects -q <"${pack}"; done
rm -f ".git/objects/${tree:0:2}/${tree:2}"
everything "the base's tree is missing" "were not fetched"

# --- other events -------------------------------------------------------------------------------

cd "$(mktemp -d "${work}/push.XXXXXX")"
for event in push workflow_dispatch schedule merge_group; do
	expect "a ${event} run, without reading git" "${event}" true false true
done
expect "no event" "" true true true "name is empty"

# --- the output file ----------------------------------------------------------------------------

base
echo new >docs/a.md
merge
echo earlier=1 >"${work}/out"
EVENT=pull_request PR_HEAD="${head}" RULES_FILE="${rules}" GITHUB_OUTPUT="${work}/out" "${script}" >"${work}/log" 2>&1
if [[ "$(cat "${work}/out")" == $'earlier=1\ncode=false\ndeps=false\nheavy=false' ]]; then
	report "earlier outputs are kept" ok
else
	report "earlier outputs are kept" "$(cat "${work}/out")"
fi

echo "ci-changes: ${passed} passed, ${failed} failed"
[[ ${failed} -eq 0 && ${passed} -gt 0 ]]
