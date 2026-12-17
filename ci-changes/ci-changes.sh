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
# Decides, from the commit a CI run checked out, which of its jobs the run may skip.
#
# Off a pull request nothing is skipped but the dependency audit: code=true, heavy=true,
# deps=false. A push is checked whole for the release that may follow it, and a newly published
# advisory must not turn the default branch red.
#
# On a pull request, HEAD must be the merge commit GitHub built: exactly two parents, the second
# the pull request's head. The paths it changes against its first parent are matched with the rules
# file of that first parent, the base, so a pull request is judged by the rules it would replace,
# and a re-run decides from the same commit whatever the pull request has become since.
#
# It fails closed. When it cannot establish the decision, every output is true and a warning says
# why: no merge commit, a parent or a tree that was not fetched, a diff that fails or lists nothing,
# a rules file that is missing, empty or malformed, a change to the rules file itself, or a path no
# rule matches. A shallow clone is not refused as such: fetch-depth: 2 is one, and holds all of the
# above.
#
# The rules file: one "<outputs> <glob>" rule per line, the first match wins.
#
#   # a comment
#   code,deps   Cargo.lock
#   none        docs/*
#   code        src/*
#
# <outputs> is none, or a comma-separated list of code, deps and heavy: the outputs a changed path
# matching the rule makes true. In a <glob>, * matches any characters, / included, and every other
# character matches itself; only letters, digits, space and . _ / @ + - * are accepted, and a glob
# of nothing but * is refused, since no path would be unknown any more. An output no rule names
# stays true.
#
# Environment:
#   EVENT          the event's name (github.event_name)
#   PR_HEAD        the pull request's head commit (github.event.pull_request.head.sha)
#   RULES_FILE     the rules file's path in the repository
#   GITHUB_OUTPUT  code, deps and heavy are appended to it, once, each exactly true or false

set -euo pipefail

# Paths are bytes: in another locale * would not match a name that is not valid in it.
export LC_ALL=C

EVENT="${EVENT:-}"
PR_HEAD="${PR_HEAD:-}"
RULES_FILE="${RULES_FILE:-}"
: "${GITHUB_OUTPUT:?GITHUB_OUTPUT is not set}"

OUTPUTS=(code deps heavy)

# Writes the decision. GitHub's expressions compare strings case-insensitively, so FALSE would skip
# a job too: nothing but the exact lowercase pair may reach an output.
decide() {
	local value
	for value in "$@"; do
		if [[ "${value}" != true && "${value}" != false ]]; then
			echo "::error::ci-changes: refusing to write '${value}': not exactly true or false; nothing was written" >&2
			exit 1
		fi
	done
	printf 'code=%s\ndeps=%s\nheavy=%s\n' "$1" "$2" "$3" >>"${GITHUB_OUTPUT}"
	echo "ci-changes: code=$1 deps=$2 heavy=$3"
	exit 0
}

everything() {
	echo "::warning title=ci-changes::$1; every check runs."
	decide true true true
}

[[ -n "${EVENT}" ]] || everything "the event's name is empty"
if [[ "${EVENT}" != pull_request ]]; then
	echo "ci-changes: a ${EVENT} run checks everything but the advisories"
	decide true false true
fi

[[ "${PR_HEAD}" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || everything "the pull request's head commit is not known"
[[ "${RULES_FILE}" =~ ^[A-Za-z0-9._@+-]+(/[A-Za-z0-9._@+-]+)*$ ]] || everything "rules-file is not a plain repository path"
[[ ! "/${RULES_FILE}/" =~ /\.\.?/ ]] || everything "rules-file is not a plain repository path"

commits="$(git rev-list --parents -n 1 HEAD 2>/dev/null)" || everything "HEAD cannot be read"
read -r -a commits <<<"${commits}"
[[ ${#commits[@]} -eq 3 ]] ||
	everything "HEAD is not a merge commit with both its parents (check out with fetch-depth: 2)"
merge="${commits[0]}"
base="${commits[1]}"
[[ "${commits[2]}" == "${PR_HEAD}" ]] || everything "HEAD's second parent is not the pull request's head"
for object in "${base}^{commit}" "${PR_HEAD}^{commit}" "${base}^{tree}" "${merge}^{tree}"; do
	git cat-file -e "${object}" 2>/dev/null ||
		everything "the merge commit's parents were not fetched (check out with fetch-depth: 2)"
done

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

git show "${base}:${RULES_FILE}" >"${work}/rules" 2>/dev/null ||
	everything "the base commit has no readable ${RULES_FILE}"

# The rules, in order: RULE_GLOBS[i] makes RULE_OUTPUTS[i] (a space-separated list) true.
RULE_GLOBS=()
RULE_OUTPUTS=()
declare -A named=()
number=0
while IFS= read -r line || [[ -n "${line}" ]]; do
	number=$((number + 1))
	[[ ! "${line}" =~ ^[[:blank:]]*(#.*)?$ ]] || continue
	[[ "${line}" =~ ^([a-z,]+)[[:blank:]]+([A-Za-z0-9._/@+*-]|[A-Za-z0-9._/@+*-][A-Za-z0-9._/@+*\ -]*[A-Za-z0-9._/@+*-])$ ]] ||
		everything "line ${number} of the base commit's ${RULES_FILE} is not '<outputs> <glob>'"
	list="${BASH_REMATCH[1]}"
	glob="${BASH_REMATCH[2]}"
	[[ -n "${glob//\*/}" ]] ||
		everything "line ${number} of the base commit's ${RULES_FILE} matches every path"
	if [[ "${list}" == none ]]; then
		list=""
	else
		[[ "${list}" =~ ^(code|deps|heavy)(,(code|deps|heavy))*$ ]] ||
			everything "line ${number} of the base commit's ${RULES_FILE} names an unknown output"
		list="${list//,/ }"
		for output in ${list}; do
			named["${output}"]=1
		done
	fi
	RULE_GLOBS+=("${glob}")
	RULE_OUTPUTS+=("${list}")
done <"${work}/rules"
[[ ${#RULE_GLOBS[@]} -gt 0 ]] || everything "the base commit's ${RULES_FILE} has no rule"

# Both ends of a move are listed (--no-renames), each name whole whatever it holds (-z).
git diff -z --no-renames --no-relative --ignore-submodules=none --name-only "${base}" "${merge}" -- \
	>"${work}/paths" 2>/dev/null || everything "the merge commit cannot be compared with its base"

declare -A needed=()
count=0
while IFS= read -r -d '' path; do
	count=$((count + 1))
	[[ "${path}" != "${RULES_FILE}" ]] || everything "the pull request changes ${RULES_FILE}"
	match=""
	for index in "${!RULE_GLOBS[@]}"; do
		# The glob is meant to be one: its characters were checked above.
		# shellcheck disable=SC2053
		if [[ "${path}" == ${RULE_GLOBS[index]} ]]; then
			match="${index}"
			break
		fi
	done
	if [[ -z "${match}" ]]; then
		# A file name must not be able to write a workflow command: %q keeps it on one line, and no
		# "#" is left bare, since %q does not escape the one of "##[error]" beside a control character.
		printf -v shown '%q' "${path}"
		echo "ci-changes: no rule matches ${shown//\#/\\#}"
		everything "a changed path matches no rule of the base commit's ${RULES_FILE}"
	fi
	for output in ${RULE_OUTPUTS[match]}; do
		needed["${output}"]=1
	done
done <"${work}/paths"
((count > 0)) || everything "the merge commit changes no path"
echo "ci-changes: ${count} changed path(s), every one matched by a rule"

values=()
for output in "${OUTPUTS[@]}"; do
	if [[ -n "${needed[${output}]:-}" || -z "${named[${output}]:-}" ]]; then
		values+=(true)
	else
		values+=(false)
	fi
done
decide "${values[@]}"
