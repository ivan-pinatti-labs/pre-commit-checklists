#!/usr/bin/env bash

# cspell:words zizmor

: '
  Phase 1 + Phase 2: per-checklist fixture tests.

  For every hook id that has fixtures under tests/fixtures/<id>/, this:

    Phase 1: runs checklists/<id>.yaml (the same config
    scripts/run-checklist.sh dispatches to) against the should-pass
    fixtures, expecting exit 0, and against the should-fail fixtures,
    expecting a nonzero exit. Both runs also assert the hook actually
    selected the fixture file(s) rather than silently matching nothing
    ("(no files to check)"), which is the shape of defects 2 and 3.

    Phase 2: for hook ids wired into this library own dogfood
    .pre-commit-config.yaml with a file-based selector, re-runs the
    should-pass fixtures through THAT config (not the checklist file
    directly) via pre-commit run <hook-id> --config .pre-commit-config.yaml,
    asserting the hook is not skipped there either. This is the layer
    where defects 2 and 3 actually lived: a correct checklist file wired
    up with a bad types/files selector on the consumer side still
    "passes" pre-commit, because a hook matching zero files exits 0.

  checklist-github-actions is a special case: actionlint-docker own hook
  manifest anchors files to ^\.github/workflows/ at the repo root, and the
  zizmor local hook in the same checklist file anchors its own files to
  ^\.github/workflows/.*\.ya?ml$ for the identical reason, so a fixture
  under tests/fixtures/ can never match either hook there. Phase 1 for
  this one hook therefore runs against
  tests/config/checklist-github-actions.override.yaml instead, which
  re-points both pinned hooks at any YAML file. Phase 2 (dogfood wiring,
  against this repo own real .github/workflows/) is handled separately by
  test_github_actions_dogfood_wiring below, against real files rather
  than fixtures, since a fixture cannot satisfy either hook own real
  selector; see tests/README.md.

  checklist-git-valid-branches, checklist-git-commit-msg and
  checklist-git-protected-branches are not file-content hooks (branch name
  / commit message / current branch, not file contents) and have no
  fixtures here by design; they are covered by tests/scripts/lint_shell.sh
  (the first two) and the protected-branch check in this script (the
  third, via a scratch repo on different branch names, not file fixtures).

  Exit status: 0 if every assertion passed, 1 otherwise.
'

set -o errexit
set -o pipefail
set -o nounset

HERE=$(dirname "$(realpath "${0}")")
REPO_ROOT=$(realpath "${HERE}/../..")
# shellcheck source=../lib/harness.sh
source "${HERE}/../lib/harness.sh"

cd "${REPO_ROOT}"

PC=$(resolve_pre_commit)

# Hook ids wired into the dogfood .pre-commit-config.yaml with a
# file-based selector (i.e. not always_run / not commit-msg-stage-only).
# Kept in sync by hand with .pre-commit-config.yaml; if you add a checklist
# to that file, add its id here too so Phase 2 covers it.
DOGFOOD_WIRED="checklist-basic checklist-spell checklist-json checklist-markdown checklist-toml checklist-xml checklist-yaml checklist-security-credentials checklist-security-sast checklist-dev-dotenv checklist-dev-editorconfig checklist-dev-shell checklist-dev-python checklist-dev-terraform checklist-dev-tofu checklist-dev-javascript checklist-dev-typescript checklist-dev-docker checklist-dev-make checklist-dev-cpp"

is_dogfood_wired() {
  case " ${DOGFOOD_WIRED} " in
  *" ${1} "*) return 0 ;;
  *) return 1 ;;
  esac
}

# test_checklist <hook-id> [config-file]
test_checklist() {
  __id="${1}"
  __config="${2:-checklists/${__id}.yaml}"
  __fix_dir="tests/fixtures/${__id}"

  if [[ ! -d "${__fix_dir}" ]]; then
    fail "${__id}: no fixtures directory at ${__fix_dir}"
    return
  fi

  section "${__id}"

  for __kind in should-pass should-fail; do
    __dir="${__fix_dir}/${__kind}"
    if [[ ! -d "${__dir}" ]]; then
      fail "${__id}/${__kind}: missing fixture directory"
      continue
    fi
    mapfile -t __files < <(find "${__dir}" -type f | sort)
    if [[ "${#__files[@]}" -eq 0 ]]; then
      fail "${__id}/${__kind}: no fixture files found"
      continue
    fi

    run_hook "${PC}" "${__config}" "" "${__files[@]}"
    __exit="${HOOK_EXIT}"
    __output="${HOOK_OUTPUT}"

    HOOK_OUTPUT="${__output}"
    assert_selected "${__id}/${__kind}"

    HOOK_OUTPUT="${__output}"
    if [[ "${__kind}" = "should-pass" ]]; then
      assert_exit "${__id}/${__kind}" pass "${__exit}"
    else
      assert_exit "${__id}/${__kind}" fail "${__exit}"
    fi

    restore_fixtures "${__files[@]}"
  done

  # Phase 2: dogfood wiring guard (defects 2/3 shape). Should-pass fixtures
  # only; the point is purely "was the hook selected", not re-testing
  # tool behavior a second time.
  if is_dogfood_wired "${__id}"; then
    __dir="${__fix_dir}/should-pass"
    mapfile -t __files < <(find "${__dir}" -type f | sort)
    if [[ "${#__files[@]}" -gt 0 ]]; then
      run_hook "${PC}" ".pre-commit-config.yaml" "${__id}" "${__files[@]}"
      HOOK_OUTPUT="${HOOK_OUTPUT}"
      assert_selected "${__id}/dogfood-wiring"
      restore_fixtures "${__files[@]}"
    fi
  else
    echo "  (skip dogfood-wiring check for ${__id}: not file-selector-based, or a known gap, see tests/README.md)"
  fi
}

test_protected_branches() {
  section "checklist-git-protected-branches (branch-state, not file-content)"
  __scratch=$(mktemp -d /tmp/pcc-protected.XXXXXX)
  git init -q -b main "${__scratch}"
  git -C "${__scratch}" config user.email "test@example.invalid"
  git -C "${__scratch}" config user.name "test"
  echo "hello" >"${__scratch}/f.txt"
  git -C "${__scratch}" add -A

  __config="${REPO_ROOT}/checklists/checklist-git-protected-branches.yaml"

  set +o errexit
  (cd "${__scratch}" && "${PC}" run --config "${__config}" --files f.txt --verbose) >/tmp/pcc-protected-main.log 2>&1
  __exit_main=$?
  set -o errexit
  if [[ "${__exit_main}" -ne 0 ]]; then
    pass "checklist-git-protected-branches/on-main: blocked as expected"
  else
    fail "checklist-git-protected-branches/on-main: expected a block, got exit 0" "$(cat /tmp/pcc-protected-main.log)"
  fi

  git -C "${__scratch}" checkout -q -b feature/allowed-change
  set +o errexit
  (cd "${__scratch}" && "${PC}" run --config "${__config}" --files f.txt --verbose) >/tmp/pcc-protected-feature.log 2>&1
  __exit_feature=$?
  set -o errexit
  if [[ "${__exit_feature}" -eq 0 ]]; then
    pass "checklist-git-protected-branches/on-feature-branch: allowed as expected"
  else
    fail "checklist-git-protected-branches/on-feature-branch: expected exit 0" "$(cat /tmp/pcc-protected-feature.log)"
  fi

  rm -f /tmp/pcc-protected-main.log /tmp/pcc-protected-feature.log
  rm -rf "${__scratch}"
}

# checklist-github-actions dogfood-wiring, against this repo's own real
# .github/workflows/*.yml. actionlint-docker's own hook manifest anchors
# `files:` to ^\.github/workflows/ at the repo root, which a fixture
# under tests/fixtures/ can never satisfy (see the module docstring above
# and tests/README.md); this repo's real workflow files can. Only the
# selector wiring is asserted here (the hook was not skipped), not the
# workflow files' own lint cleanliness: those files are owned by a
# different part of this build and their content is out of scope for
# tests/ to gate on. Skips gracefully if no workflow exists yet.
test_github_actions_dogfood_wiring() {
  section "checklist-github-actions (dogfood wiring, real .github/workflows)"
  mapfile -t __wf_files < <(find "${REPO_ROOT}/.github/workflows" -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) 2>/dev/null | sort)
  if [[ "${#__wf_files[@]}" -eq 0 ]]; then
    echo "  (skip: no .github/workflows/*.yml in this repo yet)"
    return
  fi
  __rel_files=()
  for __f in "${__wf_files[@]}"; do
    __rel_files+=("${__f#"${REPO_ROOT}"/}")
  done
  run_hook "${PC}" ".pre-commit-config.yaml" "checklist-github-actions" "${__rel_files[@]}"
  HOOK_OUTPUT="${HOOK_OUTPUT}"
  assert_selected "checklist-github-actions/dogfood-wiring"
}

# The flake8-bandit floor in checklist-dev-python is the whole reason that
# checklist carries args at all, and a should-fail fixture alone cannot prove
# it: the fixtures directory already fails for an unrelated reason (a leftover
# pdb call), so the suite would stay green if --extend-select S were deleted
# tomorrow. This asserts the rule by name against the one fixture that is
# clean under ruff's own defaults.
test_python_security_floor() {
  section "checklist-dev-python: flake8-bandit floor"

  __fixture="tests/fixtures/checklist-dev-python/should-fail/insecure_sample.py"
  if [[ ! -f "${__fixture}" ]]; then
    fail "python security floor: fixture missing at ${__fixture}"
    return
  fi

  __asserting="tests/fixtures/checklist-dev-python/should-pass/test_asserting.py"
  if [[ ! -f "${__asserting}" ]]; then
    fail "python security floor: fixture missing at ${__asserting}"
    return
  fi

  # Both fixtures in one invocation. The S101 half needs a file that actually
  # contains an assert: insecure_sample.py has none, so on its own the "no
  # S101" assertion passes whether or not the exemption is configured, which
  # is a test that cannot fail and therefore proves nothing.
  run_hook "${PC}" "checklists/checklist-dev-python.yaml" "" "${__fixture}" "${__asserting}"
  __out="${HOOK_OUTPUT}"
  restore_fixtures "${__fixture}" "${__asserting}"

  if printf '%s' "${__out}" | grep -q "S602"; then
    pass "python security floor: S602 reported, so --extend-select S is live"
  else
    fail "python security floor: no S602 in output; the security rules are not running" "${__out}"
  fi

  if printf '%s' "${__out}" | grep -q "S101"; then
    fail "python security floor: S101 reported against a test path; the per-file ignore is not applied" "${__out}"
  else
    pass "python security floor: assert-bearing test file is exempt from S101"
  fi
}

# checklist-dev-cpp passes --check-level=exhaustive only to a cppcheck whose
# --help lists the flag (2.11 and later; 2.10 rejects it). No fixture can
# guard this against the real cppcheck in this suite's image: 2.19 takes the
# flag but no longer prints the note that makes it matter. So a stub on PATH
# plays both kinds of cppcheck and records the arguments the hook's entry
# hands it, through the real checklist file and the real pre-commit.
test_cpp_check_level() {
  section "checklist-dev-cpp: --check-level only where cppcheck has it"
  __stub=$(mktemp -d /tmp/pcc-cppcheck.XXXXXX)
  cat >"${__stub}/cppcheck" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" = --help ]]; then
  if [[ "${STUB_HAS_CHECK_LEVEL}" = 1 ]]; then echo "    --check-level=<level>"; fi
  exit 0
fi
printf '%s\n' "$@" >"${STUB_ARGS}"
STUB
  chmod +x "${__stub}/cppcheck"

  for __has in 1 0; do
    rm -f "${__stub}/args"
    set +o errexit
    __out=$(PATH="${__stub}:${PATH}" STUB_HAS_CHECK_LEVEL="${__has}" STUB_ARGS="${__stub}/args" "${PC}" run --config checklists/checklist-dev-cpp.yaml cppcheck-cpp --files tests/fixtures/checklist-dev-cpp/should-pass/greeter.cpp 2>&1)
    set -o errexit
    __name="checklist-dev-cpp/check-level (cppcheck --help lists it: ${__has})"
    if [[ ! -f "${__stub}/args" ]]; then
      fail "${__name}: the stub cppcheck was never called" "${__out}"
      continue
    fi
    if grep -qx -- '--check-level=exhaustive' "${__stub}/args"; then __got=1; else __got=0; fi
    if [[ "${__got}" = "${__has}" ]]; then
      pass "${__name}: --check-level=exhaustive passed: ${__got}"
    else
      fail "${__name}: --check-level=exhaustive passed: ${__got}, expected ${__has}" "$(cat "${__stub}/args")"
    fi
  done
  rm -rf "${__stub}"
}

# checklist-dev-cpp checks every .h as C++ unless .cppcheck-c-headers exists
# at the repo root, which routes them to the C hook instead. Real cppcheck,
# three cases: without the marker a bug in a .h is reported by the C++ hook
# alone; with it, a header that is valid C but not C++ passes with the C hook
# running, and the same bug is reported by the C hook alone. The headers are
# written at run time, outside tests/fixtures/, because the dogfood config
# runs the default configuration over committed files.
test_cpp_c_headers() {
  section "checklist-dev-cpp: .cppcheck-c-headers checks .h as C"
  __dir=$(mktemp -d "${REPO_ROOT}/tests/.cpp-c-headers.XXXXXX")
  printf 'struct namespace {\n  int x;\n};\n' >"${__dir}/c_only.h"
  printf 'static int last(void) {\n  int v[4] = {1, 2, 3, 4};\n  return v[4];\n}\n' >"${__dir}/c_bug.h"
  __cfg="checklists/checklist-dev-cpp.yaml"

  # A checkout of a consumer, or a developer trying the switch, may already
  # have its own marker: set it aside, and put it back however this exits.
  # INT and TERM restore and then exit, so the test cannot carry on and write
  # a marker again; restore_c_headers_marker only removes a root marker this
  # test moved aside or created, so a signal before the move loses nothing.
  # test_cpp_c_headers_interrupted below checks all of it.
  __c_headers_dir="${__dir}"
  __c_headers_ours=0
  trap 'restore_c_headers_marker' EXIT
  trap 'restore_c_headers_marker; exit 130' INT
  trap 'restore_c_headers_marker; exit 143' TERM
  if [[ -e .cppcheck-c-headers ]]; then mv .cppcheck-c-headers "${__dir}/marker.orig"; fi
  # Routing, not parser behaviour: whether C++ mode rejects c_only.h depends
  # on the cppcheck release (2.19 does, 2.13 does not), but an out of bounds
  # read is reported by all of them, so which hook fails says where the .h went.
  run_hook "${PC}" "${__cfg}" "" "${__dir}/c_bug.h"
  if [[ "${HOOK_EXIT}" -ne 0 ]] && printf '%s' "${HOOK_OUTPUT}" | grep -q arrayIndexOutOfBounds &&
    printf '%s' "${HOOK_OUTPUT}" | grep -qE '^cppcheck \(C\+\+\)\.+Failed$' &&
    printf '%s' "${HOOK_OUTPUT}" | grep -qE '^cppcheck \(C\)\.+Passed$'; then
    pass "c-headers/no marker: a .h is checked by cppcheck-cpp, not cppcheck-c (the default)"
  else
    fail "c-headers/no marker: expected arrayIndexOutOfBounds from cppcheck-cpp only (exit ${HOOK_EXIT})" "${HOOK_OUTPUT}"
  fi

  __c_headers_ours=1
  : >.cppcheck-c-headers
  run_hook "${PC}" "${__cfg}" "" "${__dir}/c_only.h"
  if [[ "${HOOK_EXIT}" -eq 0 ]] && printf '%s' "${HOOK_OUTPUT}" | grep -qE '^cppcheck \(C\)\.+Passed$'; then
    pass "c-headers/marker: the C only .h passes, checked by cppcheck-c"
  else
    fail "c-headers/marker: expected exit 0 with cppcheck (C) Passed (exit ${HOOK_EXIT})" "${HOOK_OUTPUT}"
  fi

  run_hook "${PC}" "${__cfg}" "" "${__dir}/c_bug.h"
  # The C++ hook would report this bug too, so the C hook has to be the one
  # that failed and the C++ hook the one that dropped the file and passed.
  if [[ "${HOOK_EXIT}" -ne 0 ]] && printf '%s' "${HOOK_OUTPUT}" | grep -q arrayIndexOutOfBounds &&
    printf '%s' "${HOOK_OUTPUT}" | grep -qE '^cppcheck \(C\)\.+Failed$' &&
    printf '%s' "${HOOK_OUTPUT}" | grep -qE '^cppcheck \(C\+\+\)\.+Passed$'; then
    pass "c-headers/marker: a bug in a C .h is reported by cppcheck-c, not cppcheck-cpp"
  else
    fail "c-headers/marker: expected arrayIndexOutOfBounds from cppcheck-c only (exit ${HOOK_EXIT})" "${HOOK_OUTPUT}"
  fi

  restore_c_headers_marker
  trap - EXIT INT TERM
}

# Used by test_cpp_c_headers, directly and from its trap. Idempotent.
restore_c_headers_marker() {
  [[ -n "${__c_headers_dir:-}" ]] || return 0
  if [[ -e "${__c_headers_dir}/marker.orig" ]]; then
    # Cleared before the move: a signal landing right after it re-enters
    # this function, which must then see no marker of its own to delete.
    __c_headers_ours=0
    rm -f "${REPO_ROOT}/.cppcheck-c-headers"
    mv "${__c_headers_dir}/marker.orig" "${REPO_ROOT}/.cppcheck-c-headers"
  elif [[ "${__c_headers_ours:-0}" = 1 ]]; then
    rm -f "${REPO_ROOT}/.cppcheck-c-headers"
  fi
  rm -rf "${__c_headers_dir}"
  __c_headers_dir=""
  __c_headers_ours=0
}

# Interrupts test_cpp_c_headers with SIGTERM at four points, in a subshell,
# with and without a marker of the developer's own already at the root:
# before the marker is moved aside (by wrapping mv; only when there is one
# to move), after it is, after the test has written its own, and just after
# the restore moves the original back. Every time, the original has to be back (or
# no marker left if there was none), no temporary directory left behind, and
# the subshell has to stop with 143 rather than carry on. run_hook is stubbed
# out in the subshell: what is under test here is the cleanup, not cppcheck.
test_cpp_c_headers_interrupted() {
  section "checklist-dev-cpp: .cppcheck-c-headers survives an interrupted test"
  # Runs in a scratch directory standing in for the repository root, never
  # in the real one, so interrupting the suite itself cannot touch a real
  # marker. run_hook is stubbed, so nothing here needs the checklists.
  __sandbox=$(mktemp -d /tmp/pcc-c-headers.XXXXXX)
  for __orig in yes no; do
    for __at in before-move hook-1 hook-2 after-restore-move; do
      # With no marker there is nothing to move aside or back.
      if [[ "${__orig}" = no ]] && [[ "${__at}" = before-move || "${__at}" = after-restore-move ]]; then continue; fi
      rm -rf "${__sandbox:?}/root"
      mkdir -p "${__sandbox}/root/tests"
      if [[ "${__orig}" = yes ]]; then echo "developer marker" >"${__sandbox}/root/.cppcheck-c-headers"; fi
      set +o errexit
      (
        cd "${__sandbox}/root" || exit 1
        REPO_ROOT="${__sandbox}/root"
        __calls=0
        run_hook() {
          __calls=$((__calls + 1))
          HOOK_EXIT=0 HOOK_OUTPUT=""
          if [[ "${__at}" = "hook-${__calls}" ]]; then kill -TERM "${BASHPID}"; fi
          return 0
        }
        # mv is wrapped to signal before the move aside (the first mv) or
        # just after the move back during the restore (the second), which
        # is when bash would run a trap for a signal that arrived mid-move.
        __mvs=0
        mv() {
          __mvs=$((__mvs + 1))
          if [[ "${__at}" = before-move && "${__mvs}" = 1 ]]; then kill -TERM "${BASHPID}"; fi
          command mv "$@"
          if [[ "${__at}" = after-restore-move && "${__mvs}" = 2 ]]; then kill -TERM "${BASHPID}"; fi
        }
        test_cpp_c_headers
        exit 0
      ) >/dev/null 2>&1
      __status=$?
      set -o errexit
      __name="c-headers/interrupted (marker before: ${__orig}, at: ${__at})"
      __left=$(find "${__sandbox}/root/tests" -maxdepth 1 -name '.cpp-c-headers.*' | head -n 1)
      if [[ "${__orig}" = yes ]]; then
        __marker_ok=$([[ "$(cat "${__sandbox}/root/.cppcheck-c-headers" 2>/dev/null)" = "developer marker" ]] && echo 1 || echo 0)
      else
        __marker_ok=$([[ ! -e "${__sandbox}/root/.cppcheck-c-headers" ]] && echo 1 || echo 0)
      fi
      if [[ "${__status}" -eq 143 ]] && [[ "${__marker_ok}" = 1 ]] && [[ -z "${__left}" ]]; then
        pass "${__name}: stopped with 143, marker as before, nothing left behind"
      else
        fail "${__name}: status ${__status}, marker ok ${__marker_ok}, leftover '${__left}'"
      fi
    done
  done
  rm -rf "${__sandbox}"
}

# checklist-security-sast takes its rules from the consumer: every .yml,
# .yaml and .json file in .semgrep/, or the registry pack p/default when that
# folder does not exist. Each case runs the real checklist through the real
# pre-commit in a scratch repository, since the rule folder is read from the
# repository root and this one has its own. The wrapper prints the --config
# arguments it hands semgrep, so each case is checked from that line. The
# fallback case is asserted on that line alone: with the network (the hooks
# phase has it) semgrep fetches p/default and scans, without it semgrep
# fails to fetch, and either way the line names p/default.
test_sast_rule_sources() {
  section "checklist-security-sast: where the rules come from"
  __scratch=$(mktemp -d /tmp/pcc-sast.XXXXXX)
  __cfg="${REPO_ROOT}/checklists/checklist-security-sast.yaml"
  git init -q "${__scratch}"
  cp tests/fixtures/checklist-security-sast/should-fail/fetch.sh "${__scratch}/fetch.sh"

  set +o errexit
  __out=$(cd "${__scratch}" && "${PC}" run --config "${__cfg}" --files fetch.sh --verbose 2>&1)
  set -o errexit
  if printf '%s' "${__out}" | grep -qx 'semgrep rules: --config p/default'; then
    pass "sast/no .semgrep: falls back to the registry pack p/default"
  else
    fail "sast/no .semgrep: expected 'semgrep rules: --config p/default'" "${__out}"
  fi

  # A rule as JSON, beside an empty YAML rule file: the JSON
  # one has to be loaded for the finding to fail the hook, which is the
  # case semgrep itself misses when handed the folder.
  mkdir "${__scratch}/.semgrep"
  printf '%s\n' '{"rules": [{"id": "download-piped-to-shell", "languages": ["bash"], "severity": "ERROR", "message": "download piped to a shell", "pattern": "curl ... | bash ..."}]}' >"${__scratch}/.semgrep/shell.json"
  printf 'rules: []\n' >"${__scratch}/.semgrep/empty.yaml"
  set +o errexit
  __out=$(cd "${__scratch}" && "${PC}" run --config "${__cfg}" --files fetch.sh --verbose 2>&1)
  __exit=$?
  set -o errexit
  if [[ "${__exit}" -ne 0 ]] && printf '%s' "${__out}" | grep -qx 'semgrep rules: --config .semgrep/empty.yaml --config .semgrep/shell.json' &&
    printf '%s' "${__out}" | grep -q download-piped-to-shell; then
    pass "sast/.semgrep: every rule file is passed, and a .json rule fails the hook"
  else
    fail "sast/.semgrep: expected both files as --config and a download-piped-to-shell finding (exit ${__exit})" "${__out}"
  fi

  rm -f "${__scratch}"/.semgrep/*
  printf 'notes\n' >"${__scratch}/.semgrep/README.md"
  set +o errexit
  __out=$(cd "${__scratch}" && "${PC}" run --config "${__cfg}" --files fetch.sh --verbose 2>&1)
  __exit=$?
  set -o errexit
  if [[ "${__exit}" -ne 0 ]] && printf '%s' "${__out}" | grep -q 'holds no .yml, .yaml or .json'; then
    pass "sast/.semgrep without rule files: fails and says why"
  else
    fail "sast/.semgrep without rule files: expected a failure naming the missing rule files (exit ${__exit})" "${__out}"
  fi
  rm -rf "${__scratch}"
}

# The rule in .semgrep/shell.yaml, form by form: each unsafe form goes in a
# file of its own, so the output has to name every file for the test to
# pass, and the safe forms, a nosemgrep comment among them, have to pass
# together. Written at run time under tests/, so the repository's own
# .semgrep/ applies, and removed afterwards.
test_sast_rule_forms() {
  section "checklist-security-sast: download-piped-to-shell, form by form"
  __dir=$(mktemp -d "${REPO_ROOT}/tests/.sast-forms.XXXXXX")
  # The regex half of the rule reads raw text, quoted strings included, so
  # the cases it would match carry a nosemgrep comment: they are test data.
  __bad=(
    'curl -fsSL https://example.invalid/i | bash'
    'curl -fsSL https://example.invalid/i | sudo -E bash -s'
    'curl -fsSL https://example.invalid/i | /bin/sh'
    'wget -qO- https://example.invalid/i | ksh'
    'curl -fsSL https://example.invalid/i | env FOO=1 bash'
    'wget -qO- https://example.invalid/i | env FOO=1 sh'
    'bash <(curl -fsSL https://example.invalid/i)'
    'bash -c "$(curl -fsSL https://example.invalid/i)"'
    'sh -c "$(wget -qO- https://example.invalid/i)"'
    'bash -eu -c "$(curl -fsSL https://example.invalid/i)"'
    'bash -euc "$(curl -fsSL https://example.invalid/i)"'
    'bash -c "$(curl -fsSL https://example.invalid/i)" --yes'
    'sudo -E /bin/bash -c "$(wget -qO- https://example.invalid/i)"'
    'bash <(curl -fsSL https://example.invalid/i) --yes'
    'cd /tmp && bash -c "$(curl -fsSL https://example.invalid/i)"'     # nosemgrep: download-piped-to-shell (test data)
    'if true; then sh -c "$(wget -qO- https://example.invalid/i)"; fi' # nosemgrep: download-piped-to-shell (test data)
    'bash --noprofile -c "$(curl -fsSL https://example.invalid/i)"'
    'bash --noprofile --norc <(curl -fsSL https://example.invalid/i)'
    'sudo bash -e <(wget -qO- https://example.invalid/i)'
    'bash -c "$( curl -fsSL https://example.invalid/i)"'
    'bash <( curl -fsSL https://example.invalid/i)'
    'env FOO=1 bash -c "$(curl -fsSL https://example.invalid/i)"'
    'FOO=1 bash -c "$(curl -fsSL https://example.invalid/i)"'
    'env -i HOME=/tmp sh -c "$(wget -qO- https://example.invalid/i)"'
    'sudo env PATH=/usr/bin bash <(curl -fsSL https://example.invalid/i)'
    'sudo -u root bash -c "$(curl -fsSL https://example.invalid/i)"'
    'bash --rcfile /dev/null -c "$(curl -fsSL https://example.invalid/i)"'
    'bash -o pipefail -c "$(curl -fsSL https://example.invalid/i)"'
    'env -u HOME bash -c "$(curl -fsSL https://example.invalid/i)"'
  )
  __good=(
    'curl -fsSL -o i.sh https://example.invalid/i'
    'curl -fsSL https://example.invalid/i | jq .'
    'echo hello | bash'
    'bash -c "echo hello"'
    'bash run.sh "$(curl -fsSL https://example.invalid/i)"'
    'bash consume.sh -c "$(curl -fsSL https://example.invalid/i)"'
    'bash consume.sh <(curl -fsSL https://example.invalid/i)'
    'env FOO=1 bash consume.sh "$(curl -fsSL https://example.invalid/i)"'
    'sudo -u root bash consume.sh -c "$(curl -fsSL https://example.invalid/i)"'
    'bash --rcfile /dev/null consume.sh <(curl -fsSL https://example.invalid/i)'
    'diff <(curl -fsSL https://example.invalid/i) local.txt'
    '# then bash -c "$(curl -fsSL https://example.invalid/i)"' # nosemgrep: download-piped-to-shell (test data)
    'curl -fsSL https://example.invalid/i | bash # nosemgrep: download-piped-to-shell'
  )
  __files=()
  for __i in "${!__bad[@]}"; do
    printf '#!/usr/bin/env bash\n%s\n' "${__bad[${__i}]}" >"${__dir}/bad${__i}.sh"
    __files+=("${__dir}/bad${__i}.sh")
  done
  run_hook "${PC}" "checklists/checklist-security-sast.yaml" "" "${__files[@]}"
  __missed=()
  for __i in "${!__bad[@]}"; do
    # A here-string, not printf | grep -q: under pipefail, grep -q exiting
    # on its first match can kill printf with SIGPIPE while it is still
    # writing this much output, and the pipeline then reads as no match.
    grep -q "bad${__i}\.sh" <<<"${HOOK_OUTPUT}" || __missed+=("${__bad[${__i}]}")
  done
  if [[ "${HOOK_EXIT}" -ne 0 ]] && [[ "${#__missed[@]}" -eq 0 ]]; then
    pass "sast/forms: all ${#__bad[@]} unsafe forms reported"
  else
    fail "sast/forms: exit ${HOOK_EXIT}, not reported: ${__missed[*]:-none}" "${HOOK_OUTPUT}"
  fi

  __files=()
  for __i in "${!__good[@]}"; do
    printf '#!/usr/bin/env bash\n%s\n' "${__good[${__i}]}" >"${__dir}/good${__i}.sh"
    __files+=("${__dir}/good${__i}.sh")
  done
  run_hook "${PC}" "checklists/checklist-security-sast.yaml" "" "${__files[@]}"
  if [[ "${HOOK_EXIT}" -eq 0 ]]; then
    pass "sast/forms: the safe forms and a nosemgrep line pass"
  else
    fail "sast/forms: expected the safe forms to pass (exit ${HOOK_EXIT})" "${HOOK_OUTPUT}"
  fi
  rm -rf "${__dir}"
}

for id in checklist-basic checklist-spell checklist-markdown checklist-json checklist-toml checklist-xml checklist-yaml checklist-security-credentials checklist-security-sast checklist-dev-dotenv checklist-dev-editorconfig checklist-dev-shell checklist-dev-python checklist-dev-terraform checklist-dev-tofu checklist-dev-javascript checklist-dev-typescript checklist-dev-docker checklist-dev-make checklist-dev-cpp; do
  test_checklist "${id}"
done

test_checklist "checklist-github-actions" "tests/config/checklist-github-actions.override.yaml"

test_github_actions_dogfood_wiring

test_python_security_floor

test_cpp_check_level

test_cpp_c_headers

test_cpp_c_headers_interrupted

test_sast_rule_sources

test_sast_rule_forms

test_protected_branches

summarize
