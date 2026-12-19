# Changelog

Notable changes that span more than one gem: documentation, CI, release tooling,
and the notes that cover a whole release. A change to one gem is in that gem's
changelog:

- [`libtmux`](https://github.com/libtmux/libtmux-ruby/blob/master/gems/libtmux/CHANGELOG.md)
- [`libtmux-async`](https://github.com/libtmux/libtmux-ruby/blob/master/gems/libtmux-async/CHANGELOG.md)
- [`libtmux-mcp`](https://github.com/libtmux/libtmux-ruby/blob/master/gems/libtmux-mcp/CHANGELOG.md)
- [`libtmux-workspace`](https://github.com/libtmux/libtmux-ruby/blob/master/gems/libtmux-workspace/CHANGELOG.md)

Releases are numbered `0.1.N`, and each release increments `N`. The API is not
settled: pin an exact version to avoid a break. The gems are released together
at one version, so a release has a section in each changelog.

## 0.1.5 (unreleased)

## 0.1.5.alpha.3 (2026-12-19)

- Reuse `server.snapshot.sessions.map(&:name)` in `workspace_apply` and
  `workspace_failure` examples, `gems/libtmux-workspace/README.md`, and
  `docs/recipes.md`. (#213, #231)

## 0.1.5.alpha.2 (2026-12-19)

- Fix the `[Pane#send_line]` reference link in root `README.md`, update the
  `api_split_resize` example to use `Pane#send_line` and `Pane#wait_for_text`
  instead of manual polling, and list `capture`, `server_ops`, and
  `interrupt_guard` in `REVIEW.md`. (#213, #229)

## 0.1.5.alpha.1 (2026-12-18)

- Extend `scripts/lint/lint` via `RubyScripts.lint_targets` to enforce
  StandardRB across all 97 files in `gems/` and `scripts/` with zero inline
  disable comments and minimal documented `.standard.yml` exceptions. (#226)
- Resolve past symlink-dispatched shims (such as `mise`) in
  `TmuxVersionCheckTest` renamed-executable and `ReadmeCommandsTest` noop-stub
  tests, and give `MCPMutationTest` and `MCPEnrollmentTest` deadline headroom
  for shim/load latency. (#224)

## 0.1.4.alpha.5 (2026-12-18)

- Refresh `docs/reference/api.md`, `docs/reference/behavior.md`,
  `docs/reference/contracts.json`, root `README.md`, and
  `examples/api/explain_panes.rb` for tightened RBS interfaces, batched
  snapshot spawn counts, and scalar pane `-f` pushdown. (#219, #221)

## 0.1.4.alpha.4 (2026-12-18)

- Enforce named positional parameters across all shipped RBS files in
  `scripts/types` so rendered API reference pages do not fall back to
  `arg1`/`arg2`. (#216)
- Promote the tmux 3.3a+ quick start to the top of root `README.md`, move the
  tmux 3.6 `remain-on-exit`/`dead_status` example under `Drive a pane`, and
  document snapshot reuse versus per-entity snapshot launches. (#216)

## 0.1.4.alpha.3 (2026-12-06)

- Ignore the active run attempt and queued publish steps in `release-ci`
  `restore` after consolidating `release.yml` publication into one job. (#207)

## 0.1.4.alpha.2 (2026-12-06)

- Ignore replay test scratch directories in `.gitignore` so parallel unit tests
  do not alter `CompatibilityMatrix.digest`. (#204)
- Overwrite compatibility cell and report artifacts on workflow reruns and
  synchronize ZLE input in `MCPEnrollmentTest`. (#205)

## 0.1.4.alpha.1 (2026-12-06)

- Consolidate `release.yml` post-compatibility `prepare`, `publish`, and
  `github_release` into a single `publish` job under `environment: release`. (#202)
- Split static checks and packaging dry runs into a single `checks` job, run
  unit tests once per Ruby, gate docs-only PRs, move `plan` and `report` to
  `ubuntu-slim`, and limit `runtime-dependencies.yml` to dependency/workflow
  changes with PR cancelation. (#200)
- Parallelize `scripts/check` unit and integration suites across isolated
  worker sandboxes, switch `compatibility.yml` tmux cells to prebuilt
  binaries, and pass `--no-install-recommends` to `apt-get` installs. (#199)
- Isolate documentation build concurrency from publication, enable event-scoped
  Ruby and pnpm caches on `docs.yml`, run `identity` on `ubuntu-slim`, and
  switch `docs-preview-cleanup.yml` to same-repository `pull_request` close
  events. (#198)

## 0.1.3 (2026-12-05)

Core and Async can wait for visible pane text with a deadline. On tmux 3.7
or newer, they can also run a terminal program, send it input and read its
exit status and final screen. The Workspace CLI can reattach to an existing
session. Core exposes the option and hook definitions from tmux 3.8.

- The installed job recipe resumes a failed stage from its checkpoint and
  verifies the worker’s native exit status on tmux 3.6 or newer. (#192)
- Use libtmux-workspace attach with an explicit socket and session ID to
  return to an existing session. Load and attach check the terminal before
  opening an interactive client. (#163)
- Pane#wait_for_text waits for literal visible text and returns the matched
  screen. Core and Async callers can set a deadline or cancel the wait. (#190)
- The interactive Ruby quick start waits for a prompt, then checks the
  greeting and exit status of the program running in tmux. (#159)
- The split-and-resize example decodes pane output before matching a line that
  contains accented characters. (#185)
- The example checker, build diagnostic and resumable inventory job handle
  UTF-8 text in the C locale. (#193)
- A failed test prints a command to rerun that case with its original seed
  and selected tmux binary. (#165)
- The gems accept newer minor releases of their runtime dependencies,
  including json 3.1 and mcp 1.6. Sibling libtmux gems still use the same
  exact version. (#184)
- Each support script with tests lives in its own directory under `scripts/`,
  with a README and its tests, so the commands that named a file there name the
  file in the directory: `scripts/release/release-ci check COMMIT`,
  `scripts/matrix/matrix`, `scripts/ci-plan/ci-plan`,
  `scripts/examples/examples`, `scripts/docs/docs` and
  `scripts/export-docs/export-docs`. `ci-matrix.json` moved to
  `scripts/ci-plan`, and `release.rb`, `release_github.rb` and `version.rb`
  moved to `scripts/release` and `scripts/version`. `scripts/version-check` runs
  the refusal test that the `unsupported` job chose in shell, and
  `rake release:dry_run` with no tag rehearses the checkout's version. Tests
  that stood in for tmux with `#!/bin/sh` scripts now use Ruby programs.
- Installed-gem checks work with Ruby prefixes containing libtmux and still
  identify imports from a repository checkout. (#188)
- The workspace CLI guide shows which commands can plan a missing directory
  and when loading requires that directory to exist. (#164)
- Contributors can install the same tmux releases locally with
  `libtmux/mise-tmux` that Linux CI selects with `libtmux/setup-tmux`. (#168)
- The Linux pane fixture waits for tmux to record a process exit after its
  control stream closes. (#195)
- The MCP slow-reader test identifies whether the transport write expired or
  its test observer timed out. (#175)
- The repository retired `scripts/build-tmux` and `scripts/apt-get.sh` when
  the workflows adopted shared installers. The release matrix no longer repeats
  tmux checksums. The release workflow uses `scripts/release/release-ci` to
  check the source commit and restore artifacts on retry. The contributor
  guide lists the `just` cleanup recipes. (#115)
- The MCP protocol example reads complete replies, identifies which request
  timed out and closes its CLI subprocess when finished. (#189)
- The workspace compatibility guide lists the tmuxp forms the Ruby loader
  accepts and explains its refusals. (#178)
- The tmuxp catalog tests compare each file the loader accepts with a
  structure written by hand from what tmuxp documents, and build it on a
  private tmux to compare the session, window and pane tree.
  `test/fixtures/tmuxp/syntax-support.json` records each tmuxp key and form as
  supported, supported with a difference, or refused with its message. (#103)
- Open control connections through `Server#open_control`. The low-level
  `ControlConnection.open` and `ControlConnection.new` constructors are
  private. `Async::Server.open` raises `UnsupportedFeatureError` at admission.
  Use `LibTmux::Async.open(server:)` and `Scope#server` to get the scope-owned
  server. (#96)
- If the authored script in the MCP enrollment test exits before connecting,
  the fixture reports `authored script connection` and Ruby stacks after
  two seconds, so the rest of the integration suite can run. (#170)
- Core and Async can query the features and workarounds of the bound tmux
  daemon. MCP exposes the same support decisions alongside the tools the
  server permits. (#128)
- Core and Async can run a terminal program on a private or existing tmux
  server, send input, and read its exit status and bounded screen. Program
  management requires tmux 3.7 or newer. (#166)
- The unit tests load tmuxp's example catalog, with its license, through
  `LibTmux::Workspace.load`. The files the loader reads show on the docs site as
  workspace presets; each file it refuses fails with the message the test
  records.
- The support notes explain when a retained pane can report its exit status
  late on Linux and identify the tmux release containing the fix. (#180)
- The READMEs and guides state floors and link the CI matrix in the
  contributor guide, and a unit test checks that guide against
  `scripts/ci-matrix.json`. Each README example starts with its imports and
  its own tmux server, and the root README shows `Server#explain_panes`,
  `Server#run_group` and `Server#open_control`. `Server#explain_panes` has an
  API example, which the docs site shows on its page.
- The Linux Async check detects pipes left open after a failed control launch
  and verifies the same scope can open another connection. (#196)
- Timed-out or interrupted release checks clean up their child processes and
  report the original failure without a reader-thread backtrace. (#176)
- Ruby programs on the recipes page can be copied into an empty directory and
  run with the installed gems. (#187)
- The root README shows how to split a pane, send keys, capture the screen and
  resize a pane and its window. `Pane#split`, `Pane#resize` and
  `Window#resize` have an API example, which the docs site shows on each page.
- Ruby examples show how to move a window, check a layout and read a job’s
  exit status. The interactive quick start and job-exit example require
  tmux 3.6 or newer. (#171)

## 0.1.2 (2026-11-04)

Keeps every test run off the developer's tmux server, and lets an API example
name the tmux capabilities it needs, so the docs site can show the workspace
and control examples with the tmux release each one needs. The gem changelogs
have no entries for this release.

- The test suites, the matrix, the benchmark and the README runner run in a
  sandbox. Before anything starts, it removes `TMUX`, `TMUX_PANE` and every
  `LIBTMUX_SOCKET*` variable and makes an owner-only directory under `TMPDIR`
  or `/tmp` the `TMUX_TMPDIR`, so a test or command that names no socket
  reaches no server outside the run, now that a bare `Endpoint` picks one.
  A run that cannot do so stops with status 2. (#80)
- When a run ends, a tmux server left anywhere in the sandbox is stopped with
  `tmux -S <socket> kill-server` and the run fails, even if every test passed.
  The failure names the sockets and never an environment value. (#80)
- The API example `examples/api/workspace_apply.rb` writes the workspace file it
  loads, so it runs when saved alone. (#93)
- An API example lists the tmux capabilities it needs in `api.capabilities`, in
  version 2 of `examples/manifest.json`, checked against the capability
  registry. The docs export gives each API example the tmux release its page
  states; the control examples need tmux 3.7. A version 1 manifest from an
  earlier release is read and exported as before. (#93)
- `capabilities.json` lists more of the methods each capability and workaround
  can refuse: the Async server's `open_control`, `delete_buffer`,
  `new_session`, `run` and `run_group`, `Server#run_group`,
  `ControlConnection.new` and `Async::ControlConnection#exchange`. (#93)

## 0.1.1 (2026-10-31)

Applies a JSON layout only on tmux 3.8 or newer, and picks the socket tmux
would pick when a caller names none. Upgraders must pass `socket_name:` or
`socket_path:` to keep a program started inside tmux off that tmux's server,
and must give older tmux a checksummed layout instead of a JSON one.

## 0.1.0 (2026-10-25)

The first final release. Releases are numbered `0.1.N` from here on, so a
plain `gem install libtmux` installs it without `--pre`. The API is not
settled: pin an exact version to avoid a break.

### libtmux

- Releases are numbered `0.1.N` from `0.1.0`, with no `-alpha` or other
  prerelease tag unless the maintainer asks for one. The API is not
  settled: any release may change or remove exported identifiers, the
  changelog marks each break, and an exact version pin avoids one. The
  READMEs and the release guide say so.
- The README says control connections need tmux 3.7 and links
  `capabilities.json`. (#55)
- The behavior reference lists which nested commands escape the guard, on
  which releases and how each fails, and the `break-pane-misnames-windows`
  summary in `capabilities.json` says to name a nested `break-pane` on exact
  3.7 or upgrade. (#55)
- The release guide's examples use a version placeholder. (#55)

## 0.1.0.alpha.3 (2026-10-24)

Keeps the tmux 3.3a floor and refuses, before anything runs, the commands a
supported release mishandles. Upgraders must check `Server#supports_control?`
before opening a control connection, which now needs tmux 3.7, and handle
`StopIteration` from `ControlSubscription#next` and the new `pane_died` code
from `tmux_wait`.

- CI no longer runs macOS. macOS stays supported on a best-effort basis, and CI
  coverage for it is highly limited, so a macOS-only regression is not caught
  before merge. (#49)

### libtmux

- **Breaking:** Control connections need tmux 3.7 or newer. `open_control`,
  reconnect and Async control raise `UnsupportedFeatureError` on an older
  daemon before any client attaches, and nothing else leaves the 3.3a floor.
  Check the new `Server#supports_control?` first.
  [Optional features](docs/reference/behavior.md#optional-tmux-features). (#37)
- `ControlConnection#exchange` and its Async twin apply the same refusals to
  their command line, which they read as tmux does. A nameless `break-pane`
  over a control connection used to kill an exact 3.7 daemon. Raw
  `new-session -s`, `new-window -n` and `rename-*` with a colon or period in
  the name now raise `UnsupportedFeatureError` on exact 3.7, as the typed
  calls do, instead of returning tmux's failed result. (#37)

## 0.1.0.alpha.2 (2026-10-18)

Requires tmux 3.3a or newer, checked against the running daemon, and runs on
tmux 3.8 and master. Upgraders must handle a `nil` `PaneSnapshot#pid` and a
`Server.new` that contacts the daemon while it constructs.

### libtmux

- Require tmux 3.3a or newer. `Server.open`, `Server.new` and `Server.start`
  raise `UnsupportedFeatureError` before any command runs when the daemon is
  older, including unpatched 3.3, 3.1 and 3.0. The daemon's release decides,
  not the client's, so a newer client does not accept an older daemon. The
  error says to upgrade tmux and restart the server, or pin the previous
  libtmux release. Async, the workspace CLI and `libtmux-mcp` refuse the same
  way, and `workspace load` prints that message in its text and `--json`
  output, where `error.kind` is `tmux_unsupported`.
  [Supported tmux](docs/reference/behavior.md#supported-tmux). (#36)
- **Breaking:** `PaneSnapshot#pid` can now be `nil`, because tmux 3.8 reports
  no PID for a dead pane. The type changes on every tmux release in the RBS
  signatures, the `where` schema and the field catalog, so typed callers must
  handle `nil`. MCP process tracking of a pane without a PID raises
  `TargetNotFoundError`. [Migration](https://github.com/libtmux/libtmux-ruby/blob/master/MIGRATION.md). (#36)

## 0.1.0.alpha.1 (2026-09-20)

Initial alpha of the Ruby tmux suite.

### libtmux-workspace

Each gem ships RBS declarations. The [API reference](docs/reference/api.md)
links public methods to their contracts; [executable recipes](docs/recipes.md)
cover the installed packages. See the [release guide](docs/releasing.md) for
coordinated version bumps and publishing.
