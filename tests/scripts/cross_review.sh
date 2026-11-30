#!/usr/bin/env bash
#
# Behavior of scripts/cross-review.sh (the cross-review hook id) against a
# real git, run by lint_shell.sh as part of the `shell` phase.
#
# git is real, in a scratch repository with a bare origin; codex, claude
# and airlock-review are stubs. The stubs save what they were given on
# stdin to $STUB_STDIN, and answer with $STUB_ANSWER (codex into its
# --output-last-message file, claude and airlock-review on stdout), or exit
# with $STUB_EXIT. The last cases run the hook through pre-commit itself,
# the way a consumer does.
#
# script_units.sh runs every line of the same script against a stub git,
# for `make coverage`; this file is what proves it works with a real one.
#
# Exit status: 0 if every case passed, 1 otherwise.

# cspell:ignore dont (Claude Code's --permission-mode dontAsk)
set -o errexit
set -o pipefail
set -o nounset

# Run from a git hook (the pre-commit hook runs these tests), GIT_DIR,
# GIT_INDEX_FILE and the like point at the repository being committed to.
# The tests' own git must never see them.
while read -r __var; do
  unset "${__var}"
done < <(git rev-parse --local-env-vars)

__repo="$(cd "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/../.." && pwd)"
__scratch="$(mktemp -d)"
trap 'rm -rf "${__scratch}"' EXIT
__failures=0
__total=0
__status=0
mkdir "${__scratch}/bin"
# The stubs log their calls here, one line each.
export STUB_LOG="${__scratch}/calls"
: >"${STUB_LOG}"
# pre-commit is resolved before PATH changes, so the cases that run the
# hook through it find the real one.
PRE_COMMIT_BIN="$(command -v pre-commit)"
export PATH="${__scratch}/bin:${PATH}"

# stub NAME [BODY]: a command on PATH that logs `NAME args` and then runs
# BODY (default: nothing, exit 0).
stub() {
  local name="${1}" body="${2:-}"
  # shellcheck disable=SC2016 # expanded when the stub runs
  printf '#!/bin/bash\necho "%s $*" >>"${STUB_LOG}"\n%s\n' "${name}" "${body}" \
    >"${__scratch}/bin/${name}"
  chmod +x "${__scratch}/bin/${name}"
}

# run SCRIPT [ARGS...]: runs it, recording its exit status, standard output
# and standard error for check. SCRIPT is relative to the repository root,
# or absolute.
run() {
  local script="${1}"
  shift
  [[ "${script}" == /* ]] || script="${__repo}/${script}"
  : >"${STUB_LOG}"
  __status=0
  bash "${script}" "$@" >"${__scratch}/out" 2>"${__scratch}/err" </dev/null || __status=$?
}

# run_hook [ARGS...]: runs the cross-review hook id through pre-commit, the
# way a consumer does (`pre-commit run cross-review --hook-stage manual`),
# recording what run records. pre-commit prints the hook's output on its
# own standard output.
run_hook() {
  : >"${STUB_LOG}"
  __status=0
  "${PRE_COMMIT_BIN}" run cross-review --hook-stage manual "$@" \
    >"${__scratch}/out" 2>"${__scratch}/err" </dev/null || __status=$?
}

# check NAME STATUS STREAM TEXT: the last run exited STATUS and TEXT is in
# STREAM (out, err or calls), or in the file at that absolute path.
check() {
  local name="${1}" want_status="${2}" stream="${3}" want_text="${4}"
  local file="${__scratch}/${stream}"
  [[ "${stream}" == /* ]] && file="${stream}"
  __total=$((__total + 1))
  if [[ "${__status}" -ne "${want_status}" ]]; then
    echo "  FAIL: ${name}: exit ${__status}, wanted ${want_status}"
    sed 's/^/         out: /' "${__scratch}/out"
    sed 's/^/         err: /' "${__scratch}/err"
    __failures=$((__failures + 1))
  elif ! grep --quiet --fixed-strings -- "${want_text}" "${file}" 2>/dev/null; then
    echo "  FAIL: ${name}: '${want_text}' not in ${stream}"
    __failures=$((__failures + 1))
  else
    echo "  ok  : ${name}"
  fi
}

# refute NAME FILE TEXT: TEXT is not in FILE (a stream name or a path).
refute() {
  local file="${__scratch}/${2}"
  [[ "${2}" == /* ]] && file="${2}"
  __total=$((__total + 1))
  if grep --quiet --fixed-strings -- "${3}" "${file}" 2>/dev/null; then
    echo "  FAIL: ${1}: '${3}' found in ${2}"
    __failures=$((__failures + 1))
  else
    echo "  ok  : ${1}"
  fi
}

# assert NAME COMMAND [ARGS...]: COMMAND succeeds.
assert() {
  local name="${1}"
  shift
  __total=$((__total + 1))
  if "$@"; then
    echo "  ok  : ${name}"
  else
    echo "  FAIL: ${name}"
    __failures=$((__failures + 1))
  fi
}

script=scripts/cross-review.sh
# The script's own settings, as the caller may have them exported: each
# case below sets what it needs.
unset REVIEWER REVIEW_BASE REVIEW_DIR REVIEW_MAX_ROUNDS REVIEW_FORCE \
  CODEX CODEX_MODEL CODEX_EFFORT CLAUDE CLAUDE_REVIEW_MODEL CLAUDE_REVIEW_EFFORT \
  CLAUDE_MANAGED_MD REVIEW_BROKER_SOCKET
export STUB_STDIN="${__scratch}/stdin"

# The bodies expand when the stubs run, not here.
# shellcheck disable=SC2016
stub codex '
[ "$1" = --version ] && exit 0
if [ "$1" = mcp ]; then printf "%s" "${STUB_MCP:-[]}"; exit "${STUB_MCP_EXIT:-0}"; fi
cat >"${STUB_STDIN}"
[ -n "${STUB_EXIT:-}" ] && exit "${STUB_EXIT}"
out= prev=
for a in "$@"; do [ "${prev}" = --output-last-message ] && out="${a}"; prev="${a}"; done
[ -n "${out}" ] && printf "%s" "${STUB_ANSWER:-}" >"${out}"
exit 0'
# shellcheck disable=SC2016
stub claude '
[ "$1" = --version ] && exit 0
cat >"${STUB_STDIN}"
[ -n "${STUB_EXIT:-}" ] && exit "${STUB_EXIT}"
printf "%s" "${STUB_ANSWER:-}"'

# A git of its own: no user or system configuration, hooks or signing.
export HOME="${__scratch}/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset XDG_CONFIG_HOME CODEX_HOME
mkdir -p "${HOME}"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=0+test@users.noreply.github.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=0+test@users.noreply.github.com
git init --quiet --bare --initial-branch=main "${__scratch}/origin.git"
git clone --quiet "${__scratch}/origin.git" "${__scratch}/work" 2>/dev/null
work="${__scratch}/work"
cd "${work}"
git switch --quiet -c main
echo one >file.txt
git add file.txt
git commit --quiet -m "feat: first"
git push --quiet origin main
records="${work}/.cross-review/feat/topic"
printf '.cross-review/\n' >>.git/info/exclude
# Whatever the user's config says, the reviewer gets a plain diff: no
# color, no prefixes dropped, and no textconv filter hiding the change.
git config color.ui always
git config diff.noprefix true
git config diff.same.textconv "echo same #"
printf 'file.txt diff=same\n' >>.git/info/attributes

run "${script}"
check "refuses main" 1 err "cross-review: on main: review runs on a topic branch"
git switch --quiet --detach
run "${script}"
check "refuses a detached HEAD" 1 err "cross-review: detached HEAD"
git switch --quiet -c feat/topic main
run "${script}"
check "refuses an empty diff" 1 err "cross-review: no changes between origin/main and feat/topic"
echo two >>file.txt
run "${script}"
check "refuses uncommitted changes" 1 err "cross-review: uncommitted changes"
git commit --quiet -am "feat: second"
git config status.showUntrackedFiles no
touch helper.txt
run "${script}"
check "refuses untracked files, however status shows them" 1 err "cross-review: uncommitted changes"
rm helper.txt

# A submodule, whose updates and changes diff.ignoreSubmodules would
# otherwise hide.
git init --quiet --initial-branch=main "${__scratch}/lib"
git -C "${__scratch}/lib" commit --quiet --allow-empty -m "feat: lib"
git -c protocol.file.allow=always submodule --quiet add "${__scratch}/lib" lib
git commit --quiet -m "feat: add lib"
git config diff.ignoreSubmodules all
touch lib/dirty.txt
run "${script}"
check "and changes inside a submodule, however they are ignored" 1 err "cross-review: uncommitted changes"
rm lib/dirty.txt

# What `codex mcp list --json` prints, trimmed to what the script reads.
mcp_entry() {
  printf '  {\n    "name": "%s",\n    "enabled": true,\n    "transport": {\n      "type": "stdio"\n    }\n  }' "${1}"
}
mcp_two="$(printf '[\n%s,\n%s\n]' "$(mcp_entry probe)" "$(mcp_entry other-one)")"
STUB_MCP="$(printf '[\n%s\n]' "$(mcp_entry dotted.name)")" run "${script}"
check "an MCP server it cannot switch off stops it" 1 err "MCP server 'dotted.name' cannot be switched off for the review; rename it"
STUB_MCP_EXIT=1 run "${script}"
check "so does a failing MCP listing" 1 err "the codex command failed 'mcp list --json', so its MCP servers cannot be switched off"
STUB_MCP='[{"name": "a", "transport": {}}]' run "${script}"
check "and one it cannot read" 1 err "could not read the MCP server names"

git switch --quiet -c feat/instructions
mkdir -p .codex
printf '"model_instructions_file" = "notes.md"\n' >.codex/config.toml
git add .codex/config.toml
git commit --quiet -m "chore: instructions"
run "${script}"
check "a checkout with a Codex config is refused, however it spells a key" 1 err \
  "cross-review: this checkout has a .codex folder or config, which could steer the reviewer; review without it"
git rm --quiet -r .codex
mkdir -p review-config
printf 'model_instructions_file = "notes.md"\n' >review-config/config.toml
ln -s review-config .codex
git add review-config .codex
git commit --quiet -m "chore: instructions through a link"
run "${script}"
check "so is one reached through a symlink" 1 err "cross-review: this checkout has a .codex folder or config"
git switch --quiet feat/topic
git branch --quiet -D feat/instructions

git remote add upstream "${__scratch}/origin.git"
REVIEW_BASE=upstream/main REVIEW_DIR="${__scratch}/upstream" STUB_ANSWER="VERDICT: CLEAN" run "${script}"
check "a base on another remote is fetched first" 0 err "codex reviewing feat/topic against upstream/main"
git remote remove upstream
git remote set-url origin "${__scratch}/missing.git"
REVIEW_DIR="${__scratch}/offline" STUB_ANSWER="VERDICT: CLEAN" run "${script}"
check "a base that cannot be fetched is used as it is" 0 err "cross-review: could not fetch origin/main, using the local copy"
check "and the review still runs" 0 err "saved to ${__scratch}/offline/feat/topic/round-1-codex.md"
git remote set-url origin "${__scratch}/origin.git"

REVIEWER=gemini run "${script}"
check "only codex or claude" 1 err "REVIEWER must be codex or claude, not 'gemini'"
REVIEW_MAX_ROUNDS=0 run "${script}"
check "a positive round limit" 1 err "REVIEW_MAX_ROUNDS must be a positive integer, not '0'"
CODEX=no-such-codex run "${script}"
check "a reviewer CLI that runs" 1 err "the codex command failed '--version'; set CODEX to a command that runs here"
REVIEW_BASE=nowhere run "${script}"
check "a base that exists" 1 err "base 'nowhere' not found"
assert "no round recorded by a refusal" test ! -e "${records}"

STUB_ANSWER=$'All good.\n\n**VERDICT: CLEAN**\n' run "${script}"
check "round 1 clean, through Markdown" 0 err "cross-review: round 1 clean, saved to ${records}/round-1-codex.md"
check "the answer is printed" 0 out "All good."
check "and saved" 0 "${records}/round-1-codex.md" "All good."
check "codex runs read only" 0 calls "codex exec --sandbox read-only --skip-git-repo-check --ephemeral"
check "with no AGENTS.md loaded" 0 calls "-c project_doc_max_bytes=0"
check "and no configured instructions" 0 calls '-c developer_instructions=""'
check "and no skills" 0 calls "-c skills.include_instructions=false"
refute "no MCP server to switch off" calls "mcp_servers."
check "no tool bearing feature" 0 calls "--disable apps --disable plugins"
check "at the default effort" 0 calls 'model_reasoning_effort="medium"'
refute "and the Codex config's model" calls "model=\""
check "the diff reaches it on stdin" 0 "${STUB_STDIN}" "+two"
assert "the lock is released" test ! -e "${records}/.lock"
check "as a plain unified diff" 0 "${STUB_STDIN}" "+++ b/file.txt"
refute "with no color" "${STUB_STDIN}" $'\e['
check "with submodule updates" 0 "${STUB_STDIN}" "+Subproject commit"
check "web search off" 0 calls 'web_search="disabled"'
check "memories off" 0 calls "--disable memories --disable external_agent_memory_import"
refute "no warning without a global AGENTS.md" err "may still reach the reviewer"
check "after the prompt" 0 "${STUB_STDIN}" "Be adversarial"
refute "nothing declined yet" "${STUB_STDIN}" "declined them"

mkdir "${records}/.lock"
run "${script}"
check "one run at a time per branch" 1 err "cross-review: another cross-review is running on feat/topic (if none is, remove ${records}/.lock)"
rmdir "${records}/.lock"
CODEX_MODEL=m1 CODEX_EFFORT=high STUB_MCP="${mcp_two}" STUB_ANSWER=$'1. file.txt:2 is wrong\nVERDICT: FINDINGS' run "${script}"
check "round 2 findings" 3 err "cross-review: round 2 has findings, saved to ${records}/round-2-codex.md"
check "the model is passed" 3 calls 'model="m1"'
check "every configured MCP server is switched off" 3 calls \
  "-c mcp_servers.probe.enabled=false -c mcp_servers.other-one.enabled=false"
check "and the effort" 3 calls 'model_reasoning_effort="high"'

printf '%s\n' "- file.txt:2, declined: two is intended." >"${records}/declined.md"
STUB_ANSWER=$'VERDICT: CLEAN\nBut one more thing.' run "${script}"
check "only the last line is the verdict" 4 err "cross-review: no verdict line in round 3; read ${records}/round-3-codex.md"
check "declined findings are fed back" 4 "${STUB_STDIN}" "two is intended."

run "${script}"
check "the round limit stops it" 5 err "cross-review: 3 rounds done on feat/topic (REVIEW_MAX_ROUNDS=3)."
REVIEW_MAX_ROUNDS=4 STUB_EXIT=3 run "${script}"
check "a failing reviewer has a status of its own" 7 err "cross-review: codex failed with status 3; round 4 not counted"
assert "and its round is not counted" test ! -e "${records}/round-4-codex.md"
REVIEW_FORCE=1 STUB_ANSWER= run "${script}"
check "forcing past the limit says so" 6 err "round 4 past the limit of 3 (REVIEW_FORCE=1)"
check "an empty answer has its own status" 6 err "cross-review: codex exited 0 but wrote no answer; nothing saved for round 4"
assert "and is not counted" test ! -e "${records}/round-4-codex.md"
assert "its stale partial is gone" test ! -e "${records}/round-4-codex.md.partial"

mkdir -p "${HOME}/.codex"
touch "${HOME}/.codex/AGENTS.md"
rm -rf "${work}/.cross-review"
STUB_ANSWER="VERDICT: CLEAN" run "${script}"
check "a global Codex AGENTS.md is warned about" 0 err "cross-review: ${HOME}/.codex/AGENTS.md exists and may still reach the reviewer"
rm -rf "${HOME}/.codex" "${work}/.cross-review"
REVIEWER=claude CLAUDE_MANAGED_MD="${__scratch}/none" CLAUDE_REVIEW_MODEL=sonnet STUB_ANSWER=$'Fine.\nVERDICT: CLEAN' run "${script}"
check "claude reviews too" 0 err "saved to ${records}/round-1-claude.md"
check "restricted, three read only tools" 0 calls "claude -p --restricted --strict-mcp-config --tools Read,Grep,Glob --model sonnet --effort medium"
check "with no instruction files" 0 calls '"claudeMdExcludes":["**/CLAUDE.md","**/CLAUDE.local.md","**/AGENTS.md","**/rules/**"]'
check "no auto memory, no connectors" 0 calls '"autoMemoryEnabled":false,"disableClaudeAiConnectors":true'
check "without asking" 0 calls "--permission-mode dontAsk"
check "the diff on stdin" 0 "${STUB_STDIN}" "+two"
refute "no managed CLAUDE.md, no warning" err "managed CLAUDE.md"
touch "${__scratch}/managed.md"
REVIEWER=claude CLAUDE_MANAGED_MD="${__scratch}/managed.md" REVIEW_DIR="${__scratch}/managed" STUB_ANSWER="VERDICT: CLEAN" run "${script}"
check "a managed CLAUDE.md is warned about" 0 err \
  "cross-review: ${__scratch}/managed.md is a managed CLAUDE.md, which reaches the reviewer; the review is not fully blind"
REVIEWER=claude STUB_ANSWER= run "${script}"
check "an empty claude answer too" 6 err "cross-review: claude exited 0 but wrote no answer; nothing saved for round 2"
REVIEWER=claude STUB_EXIT=1 run "${script}"
check "a failing claude too" 7 err "cross-review: claude failed with status 1; round 2 not counted"
assert "leaving only its partial" test -e "${records}/round-2-claude.md.partial"

rm -rf "${work}/.cross-review"
git worktree add --quiet -b feat/side "${work}/.claude/worktrees/side" feat/topic
printf '.claude/\n' >>.git/info/exclude
cd "${work}/.claude/worktrees/side"
STUB_ANSWER="VERDICT: CLEAN" run "${script}"
check "a worktree's rounds go to the main checkout" 0 err "saved to ${work}/.cross-review/feat/side/round-1-codex.md"
REVIEW_DIR="${__scratch}/elsewhere" STUB_ANSWER="VERDICT: CLEAN" run "${script}"
check "unless REVIEW_DIR says otherwise" 0 err "saved to ${__scratch}/elsewhere/feat/side/round-1-codex.md"
caller="${work}/.claude/worktrees/side/sub"
mkdir -p "${caller}"
(cd "${caller}" && REVIEW_DIR=rel STUB_ANSWER="VERDICT: CLEAN" run "${script}" && cp "${__scratch}/err" "${__scratch}/err.rel" && echo "${__status}" >"${__scratch}/status")
__status="$(cat "${__scratch}/status")"
check "a relative REVIEW_DIR is the caller's" 0 "${__scratch}/err.rel" "saved to ${caller}/rel/feat/side/round-1-codex.md"

rm -rf "${caller}"

# Through the review broker (l2 --review in a devcontainer-airlock
# workbench): airlock-review takes the prompt, and the broker's Codex has
# no configuration to check or warn about.
# shellcheck disable=SC2016
stub airlock-review '
cat >"${STUB_STDIN}"
[ -n "${STUB_EXIT:-}" ] && exit "${STUB_EXIT}"
printf "%s" "${STUB_ANSWER:-}"'
broker_sock="${__scratch}/review.sock"
REVIEW_BROKER_SOCKET="${broker_sock}" run "${script}"
check "no broker socket" 1 err "cross-review: no review broker at ${broker_sock}; on the host: host/workbench review-login (once)"
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "${broker_sock}"
REVIEWER=claude REVIEW_BROKER_SOCKET="${broker_sock}" run "${script}"
check "the broker serves only codex" 1 err \
  "cross-review: the review broker serves only REVIEWER=codex; run REVIEWER=claude where its CLI and login are"
mkdir -p "${HOME}/.codex"
touch "${HOME}/.codex/AGENTS.md"
REVIEW_BROKER_SOCKET="${broker_sock}" STUB_MCP='bad' STUB_ANSWER="VERDICT: CLEAN" run "${script}"
check "a review through the broker" 0 calls "airlock-review --reviewer codex --effort medium"
check "its record stays in this checkout" 0 err "saved to ${work}/.claude/worktrees/side/.cross-review/feat/side/round-1-codex.md"
check "the prompt and the diff go to it" 0 "${STUB_STDIN}" "+two"
refute "no codex is run" calls "codex exec"
refute "nor asked for its MCP servers" calls "codex mcp"
refute "no global AGENTS.md warning" err "AGENTS.md exists"
rm -rf "${HOME}/.codex"
REVIEW_BROKER_SOCKET="${broker_sock}" CODEX_MODEL=gpt-x CODEX_EFFORT=high STUB_ANSWER="VERDICT: FINDINGS" run "${script}"
check "the model and effort asked for" 3 calls "airlock-review --reviewer codex --effort high --model gpt-x"
REVIEW_BROKER_SOCKET="${broker_sock}" STUB_EXIT=126 run "${script}"
check "a refusal from the broker" 7 err "cross-review: codex failed with status 126; round 3 not counted"
rm "${__scratch}/bin/airlock-review"
# A real client on PATH (an L2 image ships one) must not answer here: each
# PATH folder holding one is swapped for links to everything else in it.
no_client=""
IFS=: read -ra path_dirs <<<"${PATH}"
for d in "${path_dirs[@]}"; do
  if [[ -e "${d}/airlock-review" ]]; then
    m="$(mktemp -d "${__scratch}/path.XXXXXX")"
    for f in "${d}"/*; do
      [[ "${f##*/}" == airlock-review ]] || ln -s "${f}" "${m}/"
    done
    d="${m}"
  fi
  no_client="${no_client:+${no_client}:}${d}"
done
PATH="${no_client}" REVIEW_BROKER_SOCKET="${broker_sock}" run "${script}"
check "no client" 1 err "cross-review: REVIEW_BROKER_SOCKET is set but there is no airlock-review here; run this through l2 --review"

mkdir -p "${__scratch}/nowhere"
cd "${__scratch}/nowhere"
GIT_CEILING_DIRECTORIES="${__scratch}" run "${__repo}/${script}"
check "outside a repository" 1 err "cross-review: not inside a git repository"

# Through pre-commit, as a consumer runs it: a hook repository holding
# this checkout's .pre-commit-hooks.yaml and script as they are now
# (committed or not), pinned by commit in the reviewed repository's own
# .pre-commit-config.yaml. pre-commit runs the hook from the top of the
# reviewed repository whatever directory it is called from, and the script
# finds that repository with git, never next to itself. pre-commit folds
# every status but 0 into the hook failing, and prints the hook's own
# messages, which is how findings and failure are told apart.
hooks="${__scratch}/hooks"
mkdir -p "${hooks}/scripts"
cp "${__repo}/.pre-commit-hooks.yaml" "${hooks}/"
cp -p "${__repo}/scripts/cross-review.sh" "${hooks}/scripts/"
git -C "${hooks}" init --quiet --initial-branch=main
git -C "${hooks}" add .
git -C "${hooks}" commit --quiet -m "feat: hooks"
cd "${work}"
printf 'repos:\n  - repo: %s\n    rev: %s\n    hooks:\n      - id: cross-review\n' \
  "${hooks}" "$(git -C "${hooks}" rev-parse HEAD)" >.pre-commit-config.yaml
git add .pre-commit-config.yaml
git commit --quiet -m "chore: consume the cross-review hook"
mkdir -p sub/dir
STUB_ANSWER=$'Fine.\nVERDICT: CLEAN' run_hook
check "through pre-commit, a clean round passes" 0 out "Passed"
check "and the answer is printed" 0 out "Fine."
check "and the round is saved in the reviewed repository" 0 out "saved to ${work}/.cross-review/feat/topic/round-1-codex.md"
check "the diff is the reviewed repository's" 0 "${STUB_STDIN}" "+two"
refute "no file names are passed to it" calls "file.txt"
(cd sub/dir && STUB_ANSWER=$'1. file.txt:2 is wrong\nVERDICT: FINDINGS' run_hook && echo "${__status}" >"${__scratch}/status")
__status="$(cat "${__scratch}/status")"
check "findings fail the hook, run from a subfolder" 1 out "cross-review: round 2 has findings, saved to ${work}/.cross-review/feat/topic/round-2-codex.md"
REVIEWER=gemini run_hook
check "a failure fails it too, and says why" 1 out "REVIEWER must be codex or claude, not 'gemini'"
rm -rf sub "${work}/.cross-review"
STUB_ANSWER="VERDICT: CLEAN" run_hook
check "a manual stage hook runs only when asked for by stage" 0 out "Passed"
"${PRE_COMMIT_BIN}" run cross-review >"${__scratch}/out" 2>&1 </dev/null && __status=0 || __status=$?
check "and not at the default stage" 1 out "No hook with id \`cross-review\` in stage \`pre-commit\`"
# pre-commit sets unstaged changes aside before a hook runs, unless it is
# given --all-files (or --files): only then does the script see them.
echo three >>file.txt
STUB_ANSWER="VERDICT: CLEAN" run_hook --all-files
check "with --all-files, an unstaged change is refused" 1 out "cross-review: uncommitted changes"
STUB_ANSWER="VERDICT: CLEAN" run_hook
check "without it, pre-commit hides the change from the script" 0 out "Passed"
check "and puts it back afterwards" 0 "${work}/file.txt" "three"
git checkout --quiet -- file.txt

echo ""
echo "${__total} cases, $((__total - __failures)) passed, ${__failures} failed."
[[ "${__failures}" -eq 0 ]]
