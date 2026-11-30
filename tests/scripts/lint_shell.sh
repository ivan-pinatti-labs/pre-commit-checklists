#!/usr/bin/env bash

: '
  Phase 3: shellcheck plus behavioral assertions for scripts/*.sh.

  Covers run-checklist.sh, check-branch-name.sh (including the opt-in
  --ticket-prefixes path), check-commit-msg.sh (including --ticket-prefixes and --no-ai-attribution),
  install.sh and cross-review.sh (through tests/scripts/cross_review.sh),
  against their documented exit codes, using real scratch git repositories
  under /tmp rather than mocks.
'

set -o errexit
set -o pipefail
set -o nounset

HERE=$(dirname "$(realpath "${0}")")
REPO_ROOT=$(realpath "${HERE}/../..")
# shellcheck source=../lib/harness.sh
source "${HERE}/../lib/harness.sh"

cd "${REPO_ROOT}"

BRANCH_SCRIPT="${REPO_ROOT}/scripts/check-branch-name.sh"
MSG_SCRIPT="${REPO_ROOT}/scripts/check-commit-msg.sh"
RUN_SCRIPT="${REPO_ROOT}/scripts/run-checklist.sh"
INSTALL_SCRIPT="${REPO_ROOT}/scripts/install.sh"

run_and_capture() {
  # run_and_capture <cmd...>: sets OUT and EXIT, never aborts on nonzero.
  set +o errexit
  OUT=$("$@" 2>&1)
  EXIT=$?
  set -o errexit
}

section "shellcheck (--severity=warning, matches the shipped hook plus one notch stricter)"
if shellcheck --severity=warning "${REPO_ROOT}"/scripts/*.sh >/tmp/pcc-shellcheck.log 2>&1; then
  pass "shellcheck: scripts/*.sh clean at --severity=warning"
else
  fail "shellcheck: scripts/*.sh has warning-or-worse findings" "$(cat /tmp/pcc-shellcheck.log)"
fi
rm -f /tmp/pcc-shellcheck.log

section "check-branch-name.sh"
__scratch=$(mktemp -d /tmp/pcc-branch.XXXXXX)
git init -q -b main "${__scratch}"
git -C "${__scratch}" config user.email "test@example.invalid"
git -C "${__scratch}" config user.name "test"
echo x >"${__scratch}/f"
git -C "${__scratch}" add f

# GITHUB_HEAD_REF is unset on a developer machine and set by GitHub Actions
# on every pull_request event, so it must be cleared here or these cases
# silently stop testing what they claim to. check-branch-name.sh prefers that
# variable over the working tree's branch on purpose, because a pull_request
# checkout is a detached merge ref and `git symbolic-ref HEAD` is useless
# there. The consequence is that in CI the scratch repo below was ignored
# entirely and every case validated the real PR branch instead: two of them
# happened to expect the opposite result and failed, and the rest passed for
# the wrong reason. The precedence itself is asserted separately, further
# down, rather than left implicit.
check_branch() {
  __branch="${1}"
  shift
  git -C "${__scratch}" checkout -q -B "${__branch}"
  run_and_capture env -u GITHUB_HEAD_REF bash -c "cd '${__scratch}' && '${BRANCH_SCRIPT}' $*"
}

# Same clearing, but returns the environment override to the caller so the
# precedence rule can be exercised deliberately.
check_branch_with_head_ref() {
  __branch="${1}"
  __head_ref="${2}"
  shift 2
  git -C "${__scratch}" checkout -q -B "${__branch}"
  run_and_capture env "GITHUB_HEAD_REF=${__head_ref}" bash -c "cd '${__scratch}' && '${BRANCH_SCRIPT}' $*"
}

check_branch "main"
[[ "${EXIT}" -eq 0 ]] && pass "check-branch-name.sh: protected branch 'main' accepted" || fail "check-branch-name.sh: 'main' should be accepted" "${OUT}"

check_branch "feature/add-thing"
[[ "${EXIT}" -eq 0 ]] && pass "check-branch-name.sh: ordinary slug 'feature/add-thing' accepted" || fail "check-branch-name.sh: ordinary slug should be accepted" "${OUT}"

check_branch "BadBranchName"
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: 'BadBranchName' rejected with exit 1" || fail "check-branch-name.sh: uppercase/no-slug branch should be rejected (exit 1)" "exit=${EXIT} ${OUT}"

check_branch "proj-123-add-thing"
[[ "${EXIT}" -eq 0 ]] && pass "check-branch-name.sh: ticket-shaped slug accepted with no --ticket-prefixes given" || fail "check-branch-name.sh: ticket-shaped slug should still pass as an ordinary slug" "${OUT}"

check_branch "proj-123-add-thing" --ticket-prefixes PROJ
[[ "${EXIT}" -eq 0 ]] && pass "check-branch-name.sh: --ticket-prefixes PROJ accepts 'proj-123-add-thing'" || fail "check-branch-name.sh: --ticket-prefixes PROJ should accept a matching ticket branch" "${OUT}"

check_branch "random-no-ticket" --ticket-prefixes PROJ
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: --ticket-prefixes PROJ rejects a branch with no ticket" || fail "check-branch-name.sh: --ticket-prefixes PROJ should reject a non-ticket branch (exit 1)" "exit=${EXIT} ${OUT}"

# GITHUB_HEAD_REF precedence. This is the behaviour that made two cases above
# fail on the first real CI run, so it is asserted rather than assumed: the
# environment variable must win over the working tree's branch in both
# directions, otherwise a pull_request run would validate the wrong name.
check_branch_with_head_ref "main" "BadBranchName"
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: GITHUB_HEAD_REF overrides a valid working tree branch" || fail "check-branch-name.sh: GITHUB_HEAD_REF should be preferred over the checked out branch" "exit=${EXIT} ${OUT}"

check_branch_with_head_ref "BadBranchName" "feature/add-thing"
[[ "${EXIT}" -eq 0 ]] && pass "check-branch-name.sh: GITHUB_HEAD_REF overrides an invalid working tree branch" || fail "check-branch-name.sh: GITHUB_HEAD_REF should be preferred even when the checked out branch is invalid" "exit=${EXIT} ${OUT}"

# Dependabot and Renovate default branch names, taken verbatim from a real
# consumer repo. Both bots embed a separator character the old
# [a-z0-9]+([/-][a-z0-9]+)* pattern did not allow (an underscore in
# Dependabot's ecosystem segment, a dot in Renovate's version-range
# segment), and neither bot offers a config knob to change that segment,
# so this must pass or every bot-authored PR on a consumer repo is
# permanently red. Passed via GITHUB_HEAD_REF, not checked out, since these
# are exactly the strings GitHub Actions hands the script on a pull_request
# event.
check_branch_with_head_ref "main" "dependabot/github_actions/github-actions-151ba0d261"
[[ "${EXIT}" -eq 0 ]] && pass "check-branch-name.sh: Dependabot github_actions branch (underscore) accepted" || fail "check-branch-name.sh: Dependabot github_actions branch should be accepted" "exit=${EXIT} ${OUT}"

check_branch_with_head_ref "main" "dependabot/pre_commit/pre-commit-hooks-941c2d6198"
[[ "${EXIT}" -eq 0 ]] && pass "check-branch-name.sh: Dependabot pre_commit branch (underscore) accepted" || fail "check-branch-name.sh: Dependabot pre_commit branch should be accepted" "exit=${EXIT} ${OUT}"

check_branch_with_head_ref "main" "renovate/alpine-3.x"
[[ "${EXIT}" -eq 0 ]] && pass "check-branch-name.sh: Renovate branch with a dot (renovate/alpine-3.x) accepted" || fail "check-branch-name.sh: Renovate branch with a dot should be accepted" "exit=${EXIT} ${OUT}"

check_branch_with_head_ref "main" "renovate/github-actions"
[[ "${EXIT}" -eq 0 ]] && pass "check-branch-name.sh: Renovate branch (renovate/github-actions) accepted" || fail "check-branch-name.sh: Renovate branch should be accepted" "exit=${EXIT} ${OUT}"

# Dependabot encodes an "https://" hook repository URL into the branch name
# as "https-/", a hyphen directly followed by a slash. A consumer that names
# a pre-commit hook repo by URL gets this on every bump and cannot opt out
# of it, so rejecting it left Pre-commit permanently red on those pull
# requests. Observed on ivan-pinatti-labs/github-template#11.
check_branch_with_head_ref "main" "dependabot/pre_commit/https-/github.com/ivan-pinatti-labs/pre-commit-checklists-2.2.3"
[[ "${EXIT}" -eq 0 ]] && pass "check-branch-name.sh: Dependabot URL-encoded hook repo branch (https-/) accepted" || fail "check-branch-name.sh: Dependabot 'https-/' branch should be accepted" "exit=${EXIT} ${OUT}"

# The separator class widened for the bots above (Fix 1) must still reject
# everything it rejected before: mixed case, spaces, leading/trailing
# separators, doubled separators, and a lone hyphen/slash. GITHUB_HEAD_REF
# is used throughout, including for shapes (embedded spaces, a leading
# slash, "..") that are not even legal git ref names, since the script
# validates the string itself rather than re-deriving it from git once
# GITHUB_HEAD_REF is set.
check_branch_with_head_ref "main" "Fix/MyThing"
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: 'Fix/MyThing' (mixed case) rejected" || fail "check-branch-name.sh: 'Fix/MyThing' should be rejected (exit 1)" "exit=${EXIT} ${OUT}"

check_branch_with_head_ref "main" "name with spaces"
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: 'name with spaces' rejected" || fail "check-branch-name.sh: 'name with spaces' should be rejected (exit 1)" "exit=${EXIT} ${OUT}"

check_branch_with_head_ref "main" "UPPERCASE"
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: 'UPPERCASE' rejected" || fail "check-branch-name.sh: 'UPPERCASE' should be rejected (exit 1)" "exit=${EXIT} ${OUT}"

check_branch_with_head_ref "main" "/leading-slash"
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: '/leading-slash' rejected" || fail "check-branch-name.sh: '/leading-slash' should be rejected (exit 1)" "exit=${EXIT} ${OUT}"

check_branch_with_head_ref "main" "trailing-slash/"
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: 'trailing-slash/' rejected" || fail "check-branch-name.sh: 'trailing-slash/' should be rejected (exit 1)" "exit=${EXIT} ${OUT}"

check_branch_with_head_ref "main" "double//slash"
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: 'double//slash' rejected" || fail "check-branch-name.sh: 'double//slash' should be rejected (exit 1)" "exit=${EXIT} ${OUT}"

check_branch_with_head_ref "main" "under__score"
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: 'under__score' (doubled separator) rejected" || fail "check-branch-name.sh: 'under__score' should be rejected (exit 1)" "exit=${EXIT} ${OUT}"

check_branch_with_head_ref "main" "dot..dot"
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: 'dot..dot' (doubled separator) rejected" || fail "check-branch-name.sh: 'dot..dot' should be rejected (exit 1)" "exit=${EXIT} ${OUT}"

# The "https-/" allowance above is a single optional hyphen directly before a
# slash, and nothing wider. These two pin that down: without them, relaxing
# the pattern to a general "one or more separators" would still pass every
# other case in this file, so the narrowness would be free to erode silently.
check_branch_with_head_ref "main" "foo--/bar"
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: 'foo--/bar' (two hyphens before a slash) rejected" || fail "check-branch-name.sh: 'foo--/bar' should be rejected (exit 1)" "exit=${EXIT} ${OUT}"

check_branch_with_head_ref "main" "foo-/-bar"
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: 'foo-/-bar' (hyphen after the slash) rejected" || fail "check-branch-name.sh: 'foo-/-bar' should be rejected (exit 1)" "exit=${EXIT} ${OUT}"

check_branch_with_head_ref "main" "-leading-hyphen"
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: '-leading-hyphen' rejected" || fail "check-branch-name.sh: '-leading-hyphen' should be rejected (exit 1)" "exit=${EXIT} ${OUT}"

check_branch_with_head_ref "main" "fix/"
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: 'fix/' (trailing separator) rejected" || fail "check-branch-name.sh: 'fix/' should be rejected (exit 1)" "exit=${EXIT} ${OUT}"

# Locale independence (Fix 2). [a-z0-9] is a collation-order range, not a
# fixed ASCII set: under an accented locale such as en_US.UTF-8, bash's
# regex engine can widen [a-z] to also match letters like the a-with-accent
# in "cafe", so the exact same branch name would validate differently on a
# developer's machine than in CI depending on which locale each happens to
# run under. LC_ALL=en_US.UTF-8 is forced on the *caller* here (not just
# left ambient) specifically to try to provoke that widening; the script
# must reject this branch name regardless, because it pins LC_ALL=C
# internally. This assertion holds even on a runner where en_US.UTF-8 was
# never generated, since bash's fallback in that case is the C locale
# already; either way, the point being tested is that the script's own
# result does not depend on what locale the caller happens to be in.
run_and_capture env -u GITHUB_HEAD_REF "GITHUB_HEAD_REF=café-accents" "LC_ALL=en_US.UTF-8" "${BRANCH_SCRIPT}"
[[ "${EXIT}" -eq 1 ]] && pass "check-branch-name.sh: accented branch name rejected even under an ambient locale that widens [a-z]" || fail "check-branch-name.sh: accented branch name should be rejected regardless of the caller's ambient LC_ALL (locale independence)" "exit=${EXIT} ${OUT}"

rm -rf "${__scratch}"

section "check-commit-msg.sh"
__msg_dir=$(mktemp -d /tmp/pcc-msg.XXXXXX)

write_msg() {
  echo "${2}" >"${__msg_dir}/${1}"
}

write_msg plain.txt "feat: add login page"
run_and_capture "${MSG_SCRIPT}" "${__msg_dir}/plain.txt"
[[ "${EXIT}" -eq 0 ]] && pass "check-commit-msg.sh: plain Conventional Commit accepted" || fail "check-commit-msg.sh: plain conventional commit should be accepted" "${OUT}"

write_msg scoped.txt "fix(auth): handle expired token"
write_msg breaking.txt "feat!: remove legacy API"
write_msg breaking-scoped.txt "feat(api)!: remove legacy API"
write_msg breaking-ticket.txt "feat(PROJ-7)!: remove legacy API"
for __m in breaking breaking-scoped; do
  run_and_capture "${MSG_SCRIPT}" "${__msg_dir}/${__m}.txt"
  [[ "${EXIT}" -eq 0 ]] && pass "check-commit-msg.sh: ${__m} change marker accepted" || fail "check-commit-msg.sh: ${__m} should be accepted" "${OUT}"
done
run_and_capture "${MSG_SCRIPT}" --ticket-prefixes PROJ "${__msg_dir}/breaking-ticket.txt"
[[ "${EXIT}" -eq 0 ]] && pass "check-commit-msg.sh: --ticket-prefixes accepts a breaking change marker" || fail "check-commit-msg.sh: --ticket-prefixes should accept feat(PROJ-7)!: ..." "${OUT}"
write_msg bang-misplaced.txt "feat:! misplaced marker"
run_and_capture "${MSG_SCRIPT}" "${__msg_dir}/bang-misplaced.txt"
[[ "${EXIT}" -eq 1 ]] && pass "check-commit-msg.sh: a marker after the colon is rejected" || fail "check-commit-msg.sh: feat:! should be rejected" "exit=${EXIT} ${OUT}"
run_and_capture "${MSG_SCRIPT}" "${__msg_dir}/scoped.txt"
[[ "${EXIT}" -eq 0 ]] && pass "check-commit-msg.sh: scoped Conventional Commit accepted" || fail "check-commit-msg.sh: scoped conventional commit should be accepted" "${OUT}"

write_msg bad.txt "did some stuff"
run_and_capture "${MSG_SCRIPT}" "${__msg_dir}/bad.txt"
[[ "${EXIT}" -eq 1 ]] && pass "check-commit-msg.sh: non-conventional message rejected with exit 1" || fail "check-commit-msg.sh: non-conventional message should be rejected (exit 1)" "exit=${EXIT} ${OUT}"

write_msg ticket.txt "feat(PROJ-123): add login page"
run_and_capture "${MSG_SCRIPT}" --ticket-prefixes PROJ "${__msg_dir}/ticket.txt"
[[ "${EXIT}" -eq 0 ]] && pass "check-commit-msg.sh: --ticket-prefixes PROJ accepts a matching ticket scope" || fail "check-commit-msg.sh: --ticket-prefixes PROJ should accept feat(PROJ-123): ..." "${OUT}"

run_and_capture "${MSG_SCRIPT}" --ticket-prefixes PROJ "${__msg_dir}/plain.txt"
[[ "${EXIT}" -eq 1 ]] && pass "check-commit-msg.sh: --ticket-prefixes PROJ rejects a message with no ticket scope" || fail "check-commit-msg.sh: --ticket-prefixes PROJ should reject a message with no ticket scope (exit 1)" "exit=${EXIT} ${OUT}"

printf '%s\n\n%s\n' "feat: add login page" "Co-Authored-By: Claude <noreply@anthropic.com>" >"${__msg_dir}/coauthor.txt"
printf '%s\n\n%s\n' "feat: add login page" "Claude-Session: https://claude.ai/code/session_01ABC" >"${__msg_dir}/session.txt"
printf '%s\n\n%s\n' "feat: document setup" "OpenAI Codex session: https://chatgpt.com/codex/tasks/12345678" >"${__msg_dir}/codex-task.txt"
printf '%s\n\n%s\n' "feat: document setup" "Task: https://jules.google.com/task/987" >"${__msg_dir}/jules-task.txt"
printf '%s\n\n%s\n' "docs: link the Codex docs" "See https://developers.openai.com/codex for setup." >"${__msg_dir}/codex-docs.txt"
printf '%s\n\n%s\n' "feat: add login page" "Generated with [Claude Code](https://claude.com/claude-code)" >"${__msg_dir}/generated.txt"
printf '%s\n\n%s\n' "feat: add login page" "Co-Authored-By: A Person <person@example.com>" >"${__msg_dir}/human.txt"
printf '%s\n\n%s\n' "feat: add login page" "# Co-Authored-By: Claude <noreply@anthropic.com>" >"${__msg_dir}/comment.txt"
printf '%s\n\n%s\n' "feat: add login page" "Co-Authored-By: Devin Smith <devin.smith@example.com>" >"${__msg_dir}/devin-person.txt"
printf '%s\n\n%s\n' "feat: add login page" "Co-Authored-By: Claude Monet <claude@example.org>" >"${__msg_dir}/claude-person.txt"
printf '%s\n\n%s\n' "feat: add login page" "Co-authored-by: Copilot <175728472+Copilot@users.noreply.github.com>" >"${__msg_dir}/copilot.txt"
printf '%s\n\n%s\n' "feat: add login page" "Co-Authored-By: devin-ai-integration[bot] <158243242+devin-ai-integration[bot]@users.noreply.github.com>" >"${__msg_dir}/devin-bot.txt"
printf '%s\n\n%s\n' "feat: add login page" "Co-Authored-By: Codex <codex@openai.com>" >"${__msg_dir}/codex.txt"
printf '%s\n\n%s\n' "feat: add login page" "Co-Authored-By: Jo Doe <jo@example.com> reviewed with copilot-swe-agent[bot]" >"${__msg_dir}/bot-after.txt"
printf '%s\n\n%s\n' "feat: add login page" "Co-Authored-By: Jo Doe <jo@example.com> (formerly @openai.com>)" >"${__msg_dir}/domain-after.txt"
printf '%s\n\n%s\n' "feat: add login page" "Co-Authored-By: Claude <noreply@example.com>" >"${__msg_dir}/claude-name.txt"
for __m in coauthor session generated copilot devin-bot codex claude-name codex-task jules-task; do
  run_and_capture "${MSG_SCRIPT}" --no-ai-attribution "${__msg_dir}/${__m}.txt"
  [[ "${EXIT}" -eq 1 ]] && pass "check-commit-msg.sh: --no-ai-attribution rejects ${__m}" || fail "check-commit-msg.sh: --no-ai-attribution should reject ${__m} (exit 1)" "exit=${EXIT} ${OUT}"
  run_and_capture "${MSG_SCRIPT}" "${__msg_dir}/${__m}.txt"
  [[ "${EXIT}" -eq 0 ]] && pass "check-commit-msg.sh: ${__m} accepted without --no-ai-attribution" || fail "check-commit-msg.sh: ${__m} should pass when the check is not asked for" "${OUT}"
done
for __m in human comment plain devin-person claude-person bot-after domain-after codex-docs; do
  run_and_capture "${MSG_SCRIPT}" --no-ai-attribution "${__msg_dir}/${__m}.txt"
  [[ "${EXIT}" -eq 0 ]] && pass "check-commit-msg.sh: --no-ai-attribution accepts ${__m}" || fail "check-commit-msg.sh: --no-ai-attribution should accept ${__m}" "${OUT}"
done

run_and_capture "${MSG_SCRIPT}"
[[ "${EXIT}" -eq 3 ]] && pass "check-commit-msg.sh: missing file argument rejected with exit 3" || fail "check-commit-msg.sh: missing file argument should exit 3" "exit=${EXIT} ${OUT}"

rm -rf "${__msg_dir}"

section "run-checklist.sh"
run_and_capture "${RUN_SCRIPT}"
[[ "${EXIT}" -eq 1 ]] && pass "run-checklist.sh: no arguments exits 1 (usage)" || fail "run-checklist.sh: no arguments should exit 1" "exit=${EXIT} ${OUT}"

run_and_capture "${RUN_SCRIPT}" checklist-does-not-exist tests/fixtures/checklist-toml/should-pass/config.toml
[[ "${EXIT}" -eq 2 ]] && pass "run-checklist.sh: unknown checklist name exits 2" || fail "run-checklist.sh: unknown checklist should exit 2" "exit=${EXIT} ${OUT}"

# Defect 4: a consumer args: override on a checklist-* hook id replaces
# the baked-in checklist-name argument, so run-checklist.sh receives
# whatever the consumer put in args: (here simulated with a flag-shaped
# string) as its first argument instead. This must fail loudly, pointing
# at the actual cause, not just exit nonzero.
run_and_capture "${RUN_SCRIPT}" --some-flag tests/fixtures/checklist-toml/should-pass/config.toml
if [[ "${EXIT}" -eq 2 ]] && echo "${OUT}" | grep -q "docs/overrides.md" && echo "${OUT}" | grep -q "args:"; then
  pass "run-checklist.sh: an args:-shaped first argument exits 2 with a pointer to the args: hazard in docs/overrides.md"
else
  fail "run-checklist.sh: an args:-shaped first argument should exit 2 and explain the args: override hazard" "exit=${EXIT} ${OUT}"
fi

run_and_capture "${RUN_SCRIPT}" checklist-toml tests/fixtures/checklist-toml/should-pass/config.toml
[[ "${EXIT}" -eq 0 ]] && pass "run-checklist.sh: valid checklist against a passing fixture exits 0" || fail "run-checklist.sh: passing fixture should exit 0" "exit=${EXIT} ${OUT}"

run_and_capture "${RUN_SCRIPT}" checklist-toml tests/fixtures/checklist-toml/should-fail/config.toml
[[ "${EXIT}" -ne 0 ]] && pass "run-checklist.sh: valid checklist against a failing fixture exits nonzero" || fail "run-checklist.sh: failing fixture should exit nonzero" "exit=${EXIT} ${OUT}"

# DEBUG=true must trace commands without dumping the environment: an
# earlier version of this script ran `export` here, which would print a
# canary variable's value straight into hook output, exactly the shape a
# real CI secret would leak in. set -x tracing itself (the exec line
# below) must still be present, so this also guards against DEBUG=true
# silently becoming a no-op.
PCC_TEST_SECRET_CANARY="super-secret-value-123" run_and_capture env DEBUG=true "${RUN_SCRIPT}" checklist-toml tests/fixtures/checklist-toml/should-pass/config.toml # pragma: allowlist secret
if echo "${OUT}" | grep -q "super-secret-value-123"; then
  fail "run-checklist.sh: DEBUG=true must not leak an inherited environment variable's value" "${OUT}"
else
  pass "run-checklist.sh: DEBUG=true does not leak an inherited environment variable's value"
fi
if echo "${OUT}" | grep -q "exec pre-commit run --config"; then
  pass "run-checklist.sh: DEBUG=true still traces the nested pre-commit run command"
else
  fail "run-checklist.sh: DEBUG=true should still trace the nested pre-commit run command" "${OUT}"
fi

section "install.sh"
run_and_capture "${INSTALL_SCRIPT}"
[[ "${EXIT}" -eq 1 ]] && pass "install.sh: missing --target exits 1 (usage)" || fail "install.sh: missing --target should exit 1" "exit=${EXIT} ${OUT}"

run_and_capture "${INSTALL_SCRIPT}" --target /tmp/pcc-install-does-not-exist-xyz
[[ "${EXIT}" -eq 2 ]] && pass "install.sh: nonexistent --target exits 2" || fail "install.sh: nonexistent target directory should exit 2" "exit=${EXIT} ${OUT}"

__target=$(mktemp -d /tmp/pcc-install.XXXXXX)
run_and_capture "${INSTALL_SCRIPT}" --target "${__target}" --template does-not-exist
[[ "${EXIT}" -eq 3 ]] && pass "install.sh: unknown --template exits 3" || fail "install.sh: unknown template should exit 3" "exit=${EXIT} ${OUT}"
rm -rf "${__target}"

# Happy path: bootstraps a real throwaway git repo end to end. This used to
# need a seeded .tool-versions, because asdf resolved the pre-commit shim per
# directory and a scratch repo had none of its own. Tools come from packages
# on PATH now, so a scratch repo finds them like any other directory.
__target=$(mktemp -d /tmp/pcc-install-happy.XXXXXX)
git init -q "${__target}"
run_and_capture "${INSTALL_SCRIPT}" --target "${__target}" --template minimal
if [[ "${EXIT}" -eq 0 ]] && [[ -f "${__target}/.pre-commit-config.yaml" ]] && [[ -f "${__target}/.secrets.baseline" ]] && [[ -f "${__target}/.git/hooks/pre-commit" ]]; then
  pass "install.sh: happy path bootstraps .pre-commit-config.yaml, .secrets.baseline, and the git hook"
else
  fail "install.sh: happy path did not produce the expected files" "exit=${EXIT} ${OUT}"
fi

run_and_capture "${INSTALL_SCRIPT}" --target "${__target}" --template minimal
if [[ "${EXIT}" -eq 0 ]] && echo "${OUT}" | grep -q "already exists"; then
  pass "install.sh: re-running without --force skips existing files instead of clobbering them"
else
  fail "install.sh: re-running without --force should skip existing files and still exit 0" "exit=${EXIT} ${OUT}"
fi

if [[ -e "${__target}/CONTRIBUTING.md" ]] || [[ -e "${__target}/.github" ]]; then
  fail "install.sh: community files should not appear without --community-files" "$(ls -la "${__target}")"
else
  pass "install.sh: --community-files is opt in, no community files without the flag"
fi
rm -rf "${__target}"

section "install.sh --community-files"
__target=$(mktemp -d /tmp/pcc-install-community.XXXXXX)
git init -q "${__target}"
run_and_capture "${INSTALL_SCRIPT}" --target "${__target}" --template minimal --community-files
__community_files_expected="
.github/ISSUE_TEMPLATE/bug_report.md
.github/ISSUE_TEMPLATE/feature_request.md
.github/ISSUE_TEMPLATE/question.md
.github/ISSUE_TEMPLATE/config.yml
.github/PULL_REQUEST_TEMPLATE.md
.github/FUNDING.yml
CODE_OF_CONDUCT.md
CONTRIBUTING.md
SECURITY.md
"
__all_present=true
for __f in ${__community_files_expected}; do
  [[ -f "${__target}/${__f}" ]] || __all_present=false
done
if [[ "${EXIT}" -eq 0 ]] && [[ "${__all_present}" = true ]]; then
  pass "install.sh --community-files: writes every issue/PR template, CODE_OF_CONDUCT.md, CONTRIBUTING.md, SECURITY.md, and FUNDING.yml"
else
  fail "install.sh --community-files: expected all community files to be written" "exit=${EXIT} ${OUT}"
fi

# No-clobber: a consumer retrofitting an existing repo very likely already
# has their own CONTRIBUTING.md; re-running without --force must not
# replace it.
echo "PRE-EXISTING CONTRIBUTING CONTENT" >"${__target}/CONTRIBUTING.md"
run_and_capture "${INSTALL_SCRIPT}" --target "${__target}" --template minimal --community-files
if [[ "${EXIT}" -eq 0 ]] && grep -q "PRE-EXISTING CONTRIBUTING CONTENT" "${__target}/CONTRIBUTING.md"; then
  pass "install.sh --community-files: re-running without --force does not clobber an existing CONTRIBUTING.md"
else
  fail "install.sh --community-files: existing CONTRIBUTING.md should survive a re-run without --force" "exit=${EXIT} ${OUT}"
fi

run_and_capture "${INSTALL_SCRIPT}" --target "${__target}" --template minimal --community-files --force
if [[ "${EXIT}" -eq 0 ]] && ! grep -q "PRE-EXISTING CONTRIBUTING CONTENT" "${__target}/CONTRIBUTING.md"; then
  pass "install.sh --community-files --force: overwrites an existing CONTRIBUTING.md"
else
  fail "install.sh --community-files --force: should overwrite an existing CONTRIBUTING.md" "exit=${EXIT} ${OUT}"
fi
rm -rf "${__target}"

# Generic-content gate: the shipped community templates must never carry
# this library's own name, repo URL, or maintainer identity into a
# consumer's repo. This is the one thing --community-files must never
# regress.
__community_dir="${REPO_ROOT}/templates/community"
if matches=$(grep -rIn -i 'ivan-pinatti\|ivan pinatti' "${__community_dir}" 2>/dev/null); then
  fail "install.sh --community-files: templates/community/ must not hardcode the maintainer's name or repo" "${matches}"
else
  pass "install.sh --community-files: templates/community/ carries no hardcoded maintainer name or repo URL"
fi

# Local-mode guard: --community-files against a checkout that predates this
# feature (no templates/community/ directory) must fail loudly with exit 3,
# not silently skip the community files.
__old_checkout=$(mktemp -d /tmp/pcc-old-checkout.XXXXXX)
mkdir -p "${__old_checkout}/scripts" "${__old_checkout}/templates/pre-commit-config"
cp "${INSTALL_SCRIPT}" "${__old_checkout}/scripts/install.sh"
cp "${REPO_ROOT}/templates/pre-commit-config/minimal.yaml" "${__old_checkout}/templates/pre-commit-config/minimal.yaml"
for __f in .editorconfig .cspell.json .yamllint.yml .markdownlint.yaml .lycheeignore gitignore.fragment; do
  cp "${REPO_ROOT}/templates/${__f}" "${__old_checkout}/templates/${__f}"
done
__target=$(mktemp -d /tmp/pcc-install-old-checkout.XXXXXX)
git init -q "${__target}"
run_and_capture "${__old_checkout}/scripts/install.sh" --target "${__target}" --template minimal --community-files
[[ "${EXIT}" -eq 3 ]] && pass "install.sh --community-files: a checkout with no templates/community/ exits 3" || fail "install.sh --community-files: a checkout with no templates/community/ should exit 3" "exit=${EXIT} ${OUT}"
rm -rf "${__old_checkout}" "${__target}"

# cross-review.sh has a harness of its own (stub reviewer CLIs, a scratch
# repository with a bare origin, its own HOME and git configuration), so it
# runs as its own process and counts here as one assertion; its own output
# names every case.
section "cross-review.sh"
run_and_capture "${HERE}/cross_review.sh"
if [[ "${EXIT}" -eq 0 ]]; then
  echo "${OUT}"
  pass "cross-review.sh: every case in tests/scripts/cross_review.sh passed"
else
  fail "cross-review.sh: tests/scripts/cross_review.sh failed" "${OUT}"
fi

summarize
