# Tests

<!-- cspell:words zizmor -->

Self-tests for this library own checklists, hook wiring, and shell
scripts. Nothing here consumes the library the way `templates/` teaches a
real consumer to; instead it runs the checklists directly and, for the
consumer-path and real-commit phases, builds throwaway repos under `/tmp`
that consume a tagged local clone the way a real user eventually will.

## Run everything

```shell
make test
```

That needs only podman, and runs nothing on the machine you run it on. It
is two targets. `make test_python` runs the Python tests, `tests/tools/`
under pytest and the `selectors` phase, in the pinned Python image `make
coverage` uses (`PYTHON_IMAGE` in the Makefile), so they never run on the
Python of whatever machine runs them. The source goes in on standard input
as a tar stream, nothing is mounted, every capability is dropped, and the
container has the network only for pip to install the hash locked
`tests/requirements.txt`.

`make test_suite` then runs every other phase in this repository's L2 image
(`.devcontainer/l2/Dockerfile`, on the shared devcontainer-airlock L2 image
pinned by digest), which carries everything "What each phase needs
installed" below lists. `make l2_image` builds it with podman when it is
missing, as `localhost/pre-commit-checklists-l2:<hash>`, where the hash
covers the Dockerfile and the keyrings it copies in; the build needs the
network. The packages apt resolves in it are not pinned, so to pick up their
updates, `podman rmi` the image and the next run builds it again. The
image's `docker` shim runs the container image linters (actionlint,
hadolint, dotenv-linter) from copies baked into it, so no container engine
socket is involved.

What that container gets:

- A throwaway copy of the tree, in a scratch directory: the files git would
  commit laid over a `git clone --no-hardlinks` of the checkout, so its
  `.git` is a repository of its own. The phases commit, tag and check out
  in it; nothing they do reaches your checkout, which is never mounted.
- The named volume `pre-commit-checklists-suite-cache` at
  `/root/.cache/pre-commit`, so hook environments survive between runs.
- uid 0 (the image's `HOME=/root`, and in rootless podman your own uid),
  every capability dropped, `no-new-privileges`, no environment from the
  host (proxy variables included), no home directory, no SSH agent, no
  token and no engine socket.

It runs twice on that copy. The first run has the network: it installs the
hook environments of every checklist, then runs the `hooks` phase, whose
terraform and tofu validate hooks fetch the fixtures' provider from their
registries while it runs. The second runs `shell`, `units`, `links`,
`consumer` and `commit` with `--network=none`, from the environments the
first installed. A new phase lands in the second run, so one that needs the
network fails rather than getting it quietly.

In a devcontainer-airlock workbench run it as `l2 --engine --net -- make
test`: the Python tests run in the pinned Python image through the L2
engine, and `make test_suite` runs the suite directly, since it is already
in the L2 image. A bare `make test_suite` there runs it through `l2 --net`.

The suite by itself, every phase including `selectors`, is

```shell
tests/run_tests.sh
```

Exit 0 if every phase passed, exit 1 otherwise. This is the one command a
CI workflow should call; see "Wiring into CI" below.

Run a subset by naming phases:

```shell
tests/run_tests.sh hooks shell
```

## Phases

| Phase | Script | What it checks |
| --- | --- | --- |
| `selectors` | `tests/scripts/test_selector_lint.py` | Static: no hook definition in `.pre-commit-hooks.yaml`, `checklists/*.yaml`, or `templates/pre-commit-config/*.yaml` combines `types:`/`types_or:` with `files:` on the same entry. pre-commit ANDs those keys; combining them is exactly how defects 2 and 3 happened. |
| `hooks` | `tests/scripts/check_hooks.sh` | Per checklist: a `should-pass` fixture set exits 0, a `should-fail` fixture set exits nonzero, and, critically, the hook is not silently skipped for matching zero files ("(no files to check)"). Also re-runs each `should-pass` set through the real dogfood `.pre-commit-config.yaml` by hook id, asserting the file-based selector wiring there still selects the fixture. |
| `shell` | `tests/scripts/lint_shell.sh` | `shellcheck --severity=warning` over `scripts/*.sh`, plus behavioral tests of `check-branch-name.sh`, `check-commit-msg.sh` (including the opt-in `--ticket-prefixes` path for both), `run-checklist.sh`, and `install.sh` against their documented exit codes, and `cross-review.sh` through `tests/scripts/cross_review.sh`: a scratch repository with a bare origin, stub `codex`, `claude` and `airlock-review` clients, every refusal and verdict, the review broker path, and the `cross-review` hook id run through pre-commit itself. |
| `units` | `tests/scripts/script_units.sh` | Every line of every shell script the Makefile's `SHELL_SCRIPTS` discovers (today all under `scripts/`), with git, pre-commit, detect-secrets, curl, wget and the reviewer clients (`codex`, `claude`, `airlock-review`) replaced by stubs on a PATH that holds nothing else, so it touches no network and no real repository. `install.sh` runs through a symlink in a scratch directory for its remote (piped) mode. `make coverage` runs this phase under kcov and fails below 100% of lines. |
| `consumer` | `tests/scripts/consumer_path.sh` | The `repo: <url>` + `rev: vX.Y.Z` consumer path, offline. See below. |
| `commit` | `tests/scripts/real_commit.sh` | A real `git commit` through installed hooks, covering the `commit-msg` stage. |

## Why "selected the file" matters as much as the exit code

Defects 2 and 3 both had the same shape: a hook wired with a selector
that matched zero files still reports success, because pre-commit exits 0
when a hook has nothing to check. A test that only asserts "the overall
`pre-commit run` exit code" would have passed against both bugs. Every
fixture-based assertion in `check_hooks.sh` additionally inspects the
verbose output and fails if the hook (or every sub-hook of a checklist)
reported `(no files to check)` when a fixture was actually handed to it.

This was verified directly: `checklists/checklist-dev-python.yaml`'s
selector in `.pre-commit-config.yaml` was hand-edited on a scratch copy of
that file to reintroduce defect 3 (`types_or: [python]` combined with
`files: ^requirements\.txt$`), the suite was pointed at the mutated copy,
and `tests/scripts/check_hooks.sh` went red with exactly this failure:

```text
FAIL: checklist-dev-python/dogfood-wiring: every hook reported (no files to check);
      the selector did not match the fixture, this is the defect-2/3 shape
```

The same was repeated for defect 2 (`checklist-dev-dotenv` wired to
`types: [json]`). Both reverted cleanly; the real `.pre-commit-config.yaml`
in this repo was never modified by that exercise (it lives outside
`tests/`, which is this sprint own scope).

## The consumer path: what it proves and what it does not

`tests/scripts/consumer_path.sh` and `tests/scripts/real_commit.sh` clone
this repo (a plain, read-only `git clone`, never writing back into the
original) into a throwaway directory under `/tmp`, tag *that clone* with a
throwaway tag, and point a second throwaway consumer repo own
`.pre-commit-config.yaml` at it with `repo: <clone path>` and
`rev: <that tag>`, the same shape `templates/pre-commit-config/*.yaml`
teach (`repo: https://github.com/ivan-pinatti-labs/pre-commit-checklists`,
`rev: vX.Y.Z`), except the URL is a local path instead of GitHub. Neither
script writes a tag into this repo itself; tags do not travel backwards
through a clone.

**What this proves:**

- `.pre-commit-hooks.yaml` entry paths (`entry: ./scripts/run-checklist.sh`)
  resolve correctly when pre-commit clones the repo into its own hook
  cache at a pinned rev, rather than running from a checkout that already
  happens to be the working directory. This is exactly what `repo: local`
  (the dogfood config) and a same-directory `repo: ./` never exercise.
- A consumer config written the way the shipped templates instruct
  (`repo:` + `rev:`, hook ids selected by name, selectors applied by hand
  per `docs/hook-catalogue.md`) finds those hook ids in the cloned
  `.pre-commit-hooks.yaml` and runs them successfully.
- `real_commit.sh` additionally proves a real `git commit` through that
  same `repo:`+`rev:` config is blocked at the `commit-msg` stage by a
  non-conventional message, and that the blocked commit does not land.

**What this does NOT prove:**

- That `https://github.com/ivan-pinatti-labs/pre-commit-checklists` is
  reachable, authenticates correctly, or serves the same content pre-commit
  would clone. The repository is not published yet (see the plan, Sprint
  6); nothing here touches the network for this repo specifically.
- Anything about GitHub release mechanics, tag signing, or the
  `gh repo create` / push flow.
- Real-network behavior (interrupted clones, auth prompts, rate limits).
  The clone target is a local path; pre-commit treats it like any other
  git remote, but no packets for it leave this machine.

This gate should be re-run once the repo is public, against the real URL,
before treating the consumer path as fully proven.

## Known gaps found by an earlier sprint, since resolved

An earlier sprint of `tests/` found four gaps it could not fix itself,
because the owning files sat outside that sprint's scope. All four have
since been fixed by later work; kept here as a record of what the
symptom looked like, in case any of them regress.

1. **`shfmt` in `checklist-dev-shell.yaml` was a no-op formatter check.**
   The checklist overrode shfmt's args to `["--indent", "2"]`, dropping
   the upstream `pre-commit-shfmt` hook's own default `[--write]` (consumer
   `args:` replace a hook manifest's default args rather than merging with
   them). With neither `--write`/`-w` nor `--diff`/`-d` present, `shfmt`
   printed reformatted output to stdout and always exited 0. **Fixed**:
   `checklists/checklist-dev-shell.yaml` now passes `["--indent", "2", "--write"]`.
2. **No root `.editorconfig` in this repo**, so `checklist-dev-editorconfig`
   (wired into the dogfood `.pre-commit-config.yaml`) had no rules above
   a checked file and passed trivially. **Fixed**: a root `.editorconfig`
   now exists.
3. **`checklist-github-actions` dogfood-wiring was untestable.**
   `actionlint-docker`'s own hook manifest anchors `files:` to
   `^\.github/workflows/` at the repo root, which a fixture under
   `tests/fixtures/` can never satisfy, and this repo had no
   `.github/workflows/` yet. **Fixed**: `.github/workflows/*.yml` now
   exists, and `check_hooks.sh`'s `test_github_actions_dogfood_wiring`
   asserts the selector against those real files (content correctness is
   still out of scope here; only "was the hook selected" is asserted).
4. **The dogfood `.pre-commit-config.yaml` had no `exclude:` for
   `tests/fixtures/`**, so `pre-commit run --all-files` at the repo root
   also failed against the `should-fail` fixtures themselves. **Fixed**:
   `.pre-commit-config.yaml` now has `exclude: ^tests/fixtures/[^/]+/should-fail/`.

`pre-commit run --all-files` at the repo root is expected to still fail
in exactly two ways, neither a regression: `markdown-link-check` 404s
against this repo's URL until it is published, and the protected-branches
hook fires because local work happens on `main`.

## Fixture design notes

- **Fixtures must be git-tracked before a "fixer" hook run is meaningful.**
  pre-commit detects "files were modified by this hook" (prettier,
  `ruff-format`, `end-of-file-fixer`, `requirements-txt-fixer`, ...) by
  diffing against the git index, not just by running the tool. Every
  fixture here is committed, which satisfies this; an uncommitted file
  passed straight to `pre-commit run --files` would not trigger the
  "modified" detection correctly, understating should-fail cases.
- **`check_hooks.sh` restores fixtures after every run.** Fixer hooks
  rewrite should-fail fixtures in place on their first (correctly-failing)
  run; without a restore step, a second run of the suite against the same
  working tree would find the file already fixed and silently start
  passing. `restore_fixtures()` in `tests/lib/harness.sh` runs
  `git checkout --` on every fixture file after each hook invocation, pass
  or fail, so the suite is idempotent across repeated runs. Verified by
  running `tests/scripts/check_hooks.sh` twice in a row with an identical
  result both times.
- **`.env` fixtures need `git add -f`.** The repo `.gitignore` ignores
  `.env`/`.env.local`, which is correct hygiene for a real consumer but
  means `tests/fixtures/checklist-dev-dotenv/**/.env` needed a forced add
  to get committed at all.
- **Fixtures must live inside this git repository.** `check-shebang-scripts-are-executable`
  and a few other `pre-commit-hooks` checks call `git ls-files` on the
  paths they are given; a fixture living outside the repo tree (e.g. a
  bare `/tmp` path) makes that `git ls-files` call fail outright rather
  than report a clean result. Every fixture here lives under
  `tests/fixtures/`, inside the repo.
- **Formatter fixtures must already be in the formatter's own canonical
  form.** A `should-pass` JSON/YAML fixture (Prettier) or JS/TS fixture
  (Biome, via `biome-check`) that is valid but not already formatted
  exactly the way the tool would write it counts as a failure ("files
  were modified by this hook"), not a pass. Every `should-pass` fixture
  that Prettier or Biome touches was verified to come back `(unchanged)`
  / "No fixes applied". Biome's own zero-config default is tab
  indentation, not Prettier's 2-space default; `checklist-dev-javascript.yaml`
  and `checklist-dev-typescript.yaml` pass `--indent-style=space
  --indent-width=2` to keep this repo's own JS/TS fixtures consistent
  with every other 2-space formatter here, so their `should-pass`
  fixtures are canonical against those flags, not Biome's bare defaults.
- **`name-tests-test --django` matches on path, not just filename.**
  Its hook manifest selector is `files: (^|/)tests/.+\.py$`, since this
  whole suite lives under a top-level `tests/` directory, any `.py`
  fixture here is automatically in scope for that hook, regardless of
  what `checklist-dev-python.yaml` itself does. The Python fixtures are
  named `test_sample.py` to satisfy it, matching how a real consumer
  `tests/` directory would look.
- **`checklist-github-actions` needs `tests/config/checklist-github-actions.override.yaml`.**
  See "Known gaps" above; this override file exists solely so the hook
  own real behavior (does it actually lint the workflow file content) can
  be tested from a fixture path outside `.github/workflows/`. The zizmor
  local hook added to `checklists/checklist-github-actions.yaml` has the
  identical anchoring problem as actionlint-docker (its own `files:` is
  scoped to `^\.github/workflows/`), so the override file repeats the
  whole local hook definition with a relaxed `files:`, not just a
  selector override: a `repo: local` hook has no upstream manifest for a
  consumer level override to reach into the way a `repo:` + `rev:` hook
  does. Its should-fail fixture (`security.yml`) is written specifically
  so actionlint accepts it (valid syntax, a pinned action reference) while
  zizmor still rejects it (a `pull_request_target` trigger, no
  `persist-credentials: false`, no `permissions:` block); confirmed
  directly that actionlint exits 0 and zizmor exits 14 against that exact
  file. Its should-pass fixtures needed the existing `ci.yml` updated
  (pinned `actions/checkout` reference, `persist-credentials: false`, a
  `permissions:` block added) alongside a new `security.yml`, since
  `should-pass` now has to satisfy both hooks at once, not just
  actionlint.

## What each phase needs installed

- `selectors`: Python 3 with PyYAML; `make test_python` runs it in the
  pinned Python image.
- `hooks`: `pre-commit`, network access (hook environments are built and
  cached on first use), Docker (for `actionlint-docker` and
  `hadolint-docker`), Node/npm (for the Prettier- and Biome-based
  checklists), Python 3.11+ and pip (for zizmor, installed into its own
  `language: python` environment via `additional_dependencies`; that
  floor is zizmor's own, see `docs/hook-catalogue.md` for why the hook
  definition does not pin `language_version` to enforce it), `terraform`
  and `tflint`, both provided by this repository's L2 image (for
  `checklist-dev-terraform`, which runs them against the fixtures under
  `tests/fixtures/checklist-dev-terraform/`), `tofu` (for
  `checklist-dev-tofu`, against `tests/fixtures/checklist-dev-tofu/`), a Go
  toolchain (for `checkmake` in `checklist-dev-make`, which pre-commit
  builds from source through `language: golang`; recent pre-commit
  provisions Go itself if one is not already on PATH), and `cppcheck`,
  provided by this repository's L2 image and installed from apt in CI
  (for `checklist-dev-cpp`, a
  `language: system` hook; its clang-format comes from PyPI through
  pre-commit), and Python 3.10+ and pip (for semgrep in
  `checklist-security-sast`, installed from `semgrep/pre-commit`; its
  fixtures use this repository's own rules in `.semgrep/`, so their
  findings need no network. The rule-source test's `p/default` case does
  fetch that pack from semgrep.dev, which is one reason `hooks` runs with
  the network).
- `links`: `pre-commit`, Node/npm (markdownlint-cli2 and
  markdown-link-check), and Python 3 for the throwaway local HTTP server
  that serves the phase's 404 fixture. No outbound network access: the
  dead link it checks is served from 127.0.0.1 on an ephemeral port.
- `shell`: `shellcheck`, `git`, `pre-commit`, `detect-secrets`, and Python 3
  (to create the Unix socket the review broker cases need).
- `units`: bash and coreutils only, plus Python 3 for the same socket;
  everything else is a stub.
- `consumer` / `commit`: `git`, `pre-commit`, and everything `hooks` needs
  (the throwaway consumer repos exercise the same checklists).

All of the above were available in the environment this suite was
developed and verified against; `tests/run_tests.sh` does not attempt to
detect or skip missing tools; a missing tool surfaces as a failed
assertion with the tool own error in the failure detail.

## Wiring into CI

This sprint does not touch `.github/workflows/` (owned by a different,
not-yet-run part of the build). The command a workflow should call is:

```shell
tests/run_tests.sh
```

Exit 0 means every phase passed; nonzero means at least one did. The
script needs `pre-commit` and the checklist tools on PATH, which is what
this repository's L2 image provides (`make test` runs it there), Docker for
the GitHub Actions checklist test (in L2, a shim runs the baked actionlint
instead), and network access for pre-commit to build hook environments and
for terraform and tofu to fetch providers.
