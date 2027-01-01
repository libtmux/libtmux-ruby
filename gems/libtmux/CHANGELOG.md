# Changelog

Notable changes to `libtmux`.

Releases are numbered `0.1.N`, and each release increments `N`. The API is not
settled: pin an exact version to avoid a break.

The gems are released together at one version, so every release has a section
here. Changes that span gems, such as documentation, CI and release tooling, are
in the [main changelog](../../CHANGELOG.md).

## 0.1.5 (unreleased)

- **Breaking:** The capability `owned-terminal-program` is now `program-owned`,
  the ID the libtmux ports share. `Capabilities#feature` and
  `Capabilities#supports?` raise `KeyError` for the old ID, and the
  `UnsupportedFeatureError` that a program factory raises below tmux 3.7 has
  `program-owned` in `expected`. Replace the old ID wherever a caller passes or
  compares it. `capabilities.json` and MCP's `tmux_capabilities` report the new
  ID with the tmux commands a program sends, and a second entry,
  `program-argv`, for the literal argv the program factories take. (#259)
- **Breaking:** `Program#wait` raises `ClosedError` when `close` on another
  thread or task ends the program first, whichever factory started the
  program. Depending on timing and on what the program owned, it raised
  `TargetNotFoundError` or `Cancelled` before. A cancellation of the waiter's
  own token or Async task, and its deadline, are reported as before. Rescue
  `ClosedError` around a `wait` that can race a `close`. (#259)
- **Breaking:** A terminal program gets every value in `environment:` as it is
  given. tmux replaced some of them before, among them `PATH`, so a program
  named without a directory was looked up in the caller's `PATH` and ran with
  it. Remove a `PATH` that the program must not use. The values no longer
  appear in the arguments of a tmux client, and no longer act on the library's
  own processes in the pane: an `LD_LIBRARY_PATH` with an unsuitable library
  made the start time out. (#259)
- `Program#wait` returns the exit of an application also when tmux never shows
  the title that marks the end of its output: after an unfinished escape
  sequence, while the terminal's output is suspended, or when a child or
  another client sets a title. Earlier releases knew the exit, ran to the
  deadline and raised `DeadlineExceeded`. Without the title, the last output
  can be missing from the result's screen, and `screen_truncated?` is true.
  (#259)
- A terminal program can signal its own process group, as `trap 'kill 0' EXIT`
  in a shell script does. Such a signal ended the library's supervisor, and
  `wait` raised `TargetNotFoundError` or `OutcomeUnknown` before. (#259)
- A `Program#wait` that is running when its pane is removed or respawned
  raises `TargetNotFoundError`. Depending on timing, it raised
  `OutcomeUnknown` before. (#259)
- When an application cannot start, the `TransportError` from `Program#wait`
  and `run_program` names the system error, as in `terminal program could not
  start: No such file or directory (Errno::ENOENT)`. The message ended in
  `(errno 2)` before. (#259)
- `RUBYLIB`, `RUBY_BOX` and every other variable whose name begins with
  `RUBY` no longer affect the start of a terminal program. The application
  receives them unchanged. A `socket.rb` in a `RUBYLIB` directory made the
  start time out, and `RUBY_BOX=1` added two lines to the program's screen
  before. (#259)
- A terminal program that stops itself, as `kill -STOP $$` in a shell script
  does, goes on as it would in a plain pane. It never ended before. (#259)
- A program that `timeout` runs in a terminal program can read what is typed.
  `timeout` moves to a process group of its own, where such a read hung until
  the time limit before. (#259)
- Starting or closing a terminal program on a borrowed daemon no longer runs a
  user's `after-kill-pane` hook, and no longer waits for it. Through tmux 3.7c,
  a start that was cancelled while such a hook was still to print ended the
  tmux server with every session. The hook can still run, in the background,
  when tmux keeps the pane of a process that has ended. (#259)
- Closing a program whose result `wait` has returned leaves its pane open until
  the command of a user's `pipe-pane` has read all output, for at most 30
  seconds and not past the deadline of `run_program`. The command lost what it
  had not read before. (#259)
- `Program#close` returns `nil` when the daemon ends while it runs. It could
  raise `TargetNotFoundError` before. (#257, #259)
- Closing a terminal program also ends an application that moved to a process
  group or session of its own. It kept running, and `close` returned `nil`,
  before. (#259)
- `Program::Result#screen_truncated?` and `Program::Screen#truncated?` are also
  true when rows scrolled out of the configured history. They covered only the
  64 KiB cap before. A screen now holds the full `history_lines` above the
  visible rows, where tmux dropped a tenth of them at a time before. (#259)
- A program's screen is read again when tmux ran out of time for the reply,
  which happens on a busy machine. (#259)
- A start that fails removes its pane also when a hook has made another pane
  active and the daemon has `remain-on-exit` on. The dead pane and its session
  stayed before. (#259)
- A hook that prints text no longer breaks a terminal program on a borrowed
  daemon, or `Server#new_session` and the other methods that create a window
  or pane. The start raised `CapacityError` or `DeadlineExceeded`, and with an
  `after-display-message` hook a program could return the marker of a refused
  read as its screen. (#259)
- A `CommandError` for a command that failed without an error message says that
  a failing hook can cause it. (#259)
- The `program-owned` entry in `capabilities.json` also lists `run-shell`,
  `show-options`, `list-commands` and `show-environment`, which a program sends
  when it starts, and `list-panes`, which a failed start sends. It no longer
  lists `-e` for `new-window`. (#259)

## 0.1.5.alpha.3 (2026-12-19)

- Enforce `max_bytes` after charging identity-probe stderr in
  `Capture#read_identity`, add `Internal::ServerOps.with_bound_endpoint`, and
  tighten `Server.start` `cancel:` RBS to `cancel_token`. (#213, #231)

## 0.1.5.alpha.2 (2026-12-19)

- Retry `InconsistentSnapshotError` when tmux returns `no current target`
  mid-batch with partial stdout, record `:pane_filter` reads and check budgets
  in `Capture#acquire_filtered_ids`, reuse `Internal::ServerOps` in `Operations`,
  `Options`, and `Program`, and tighten `search_panes`/`explain_panes` RBS
  signatures. (#213, #229)

## 0.1.5.alpha.1 (2026-12-18)

- Add `Internal::InterruptGuard` (`defer`, `allow`, `on_blocking`) to replace
  repeated `Thread.handle_interrupt` blocks, and add `Internal::ServerOps` to
  centralize shared `Server` helpers and reduce `__send__` dispatch. (#226)
- Conform to StandardRB across `gems/libtmux`, preserving `StopIteration`
  propagation in `ControlSubscription#next`. (#226)
- Preload `where-v1.json` at require time in `FilterExpr` to avoid blocking
  `File.binread` inside `Async`'s fiber scheduler and eliminate Ruby 4.0's
  `IO::Buffer` warning during unit runs. (#224)
- Factor explicit Linux/Darwin backend descriptors with ABI checks into
  `Internal::ProcessWait` and `Internal::ReadinessBackend` in
  `socket_readiness.rb`. (#224)

## 0.1.4.alpha.5 (2026-12-18)

- Batch `Server#snapshot` full-graph capture into a single nonce-tagged tmux
  client launch (with empty-root fallback when no sessions exist), cutting
  four-pane spawns from 4 to 1 for `server.snapshot` and `search_panes`, and
  from 17 to 5 for `list_panes.map { |p| p.snapshot.width }`. (#221)
- Compile safe scalar `:pane` predicates (`equals`, `not`, `in`, `lt`, `lte`,
  `gt`, `gte`, `and`, `or`) to tmux `-f` filters in `Server#search_panes` and
  `Server#explain_panes` (preserving `residual` for unsafe literals,
  substring operators, and relations), and update `explain_panes` RBS so
  `residual` is nullable. (#221)
- Add `Internal::Metadata.decode_row` to reuse byte-counted row decoding across
  `Metadata.decode` and batched `Capture` demultiplexing. (#221)
- Add `interface _Cancellation`, `interface _OutputStream`,
  `interface _Environment`, `cancel_token`, `target_ref`, `filter_input`, and
  a structured `explain_panes` return shape across RBS files. (#219)
- Add coverage-safe `deconstruct_keys` returning frozen hashes on
  `CapturedRecord`, `CommandResult`, `ControlEvent`, `GuardedBlock`,
  `OptionValue`, and `EntityRef`. (#219)
- Drop `keyword_init: true` from `ControlConnection::Request` (Ruby 3.2+
  accepts keyword arguments without it). (#219)

## 0.1.4.alpha.4 (2026-12-18)

- Name positional parameters in `gems/libtmux/sig/*.rbs` and document
  `Pane#wait_for_text` defaults (`interval: 0.1`, `timeout: 5.0`,
  `cancel: nil`). (#216)
- Reject unexpected blocks on `Server#search_panes`, `Server#explain_panes`,
  `Server#snapshot`, `Server#list_*`, `Server#display`, `Server#run`,
  `Server#run_group`, `Server` buffer and environment methods, `Session`
  environment methods, and `Options` / `Hooks` methods. (#214)
- Fix `Server#display(target:)` raising `NoMethodError` on handles and allow
  target-taking APIs to accept matching `EntityRef`, `Entity` handle, or
  `CapturedRecord` values while keeping `Snapshot` transport-free. (#214)
- Allow block predicates on `Selection#one`, `#one_or_nil`, and `#exists?`
  when no criteria are supplied, rejecting mixed criteria and block. (#214)
- Add `enter:` keyword (defaulting to `false`) on `Pane#send_text` and
  `Program#send_text`, plus `send_line` shortcuts (`Pane` dispatches both
  steps in one command group; `Program` uses one guarded command). (#214)
- Add `Options#get_or_nil`, `#fetch`, `#[]`, and `#[]=` (with `Hooks#get_or_nil`,
  `#fetch` defaulting `inherited: false`, and `Hooks#[]=`). (#214)
- Return `NoMatchError` from `Options#get` for absent `@` user options instead
  of leaking tmux's `invalid option:` `CommandError`. (#214)
- Add redacted `Server#inspect`, enriched redacted `CapturedRecord#inspect`,
  `CapturedRecord#to_h`, `PaneSnapshot#dead_signal`, and `BufferInfo` /
  `ClientInfo` value objects for `Server#list_buffers` and
  `Server#list_clients`. (#214)

## 0.1.4.alpha.3 (2026-12-06)

No entries for `libtmux`.

## 0.1.4.alpha.2 (2026-12-06)

No entries for `libtmux`.

## 0.1.4.alpha.1 (2026-12-06)

No entries for `libtmux`.

## 0.1.3 (2026-12-05)

- `CommandError` includes the command and the first printable line of tmux's
  error. The exception still carries the full native result. (#173)
- Typed option reads and writes accept dotted or colon-separated user keys on
  tmux 3.7. The session guide shows how to read the name stored by the daemon.
  (#181)
- Option reads preserve literal asterisks and spaces in user option names
  while reporting whether the value is inherited. (#182)
- OptionCatalog exposes the built-in option and hook definitions from tmux
  3.8, including option types, ranges, choices and scopes. (#191)
- `Server#write_buffer` raises `UnsupportedFeatureError` for an empty payload
  before sending it to tmux. Nonempty writes keep their existing behavior.
  (#172)
- Session, window and pane creation can run the daemon's configured command or
  shell. Omit the session or window name to let tmux choose it. (#186)
- `Server#list_windows` and `Server#list_panes` return empty collections when
  their bound daemon is running without sessions. (#174)

## 0.1.2 (2026-11-04)

No entries for `libtmux`.

## 0.1.1 (2026-10-31)

- `Window#select_layout` accepts a JSON layout only on tmux 3.8 or newer, and
  raw `select-layout`, including control lines, now refuses one below tmux 3.8
  instead of sending it. The `UnsupportedFeatureError` names tmux 3.8 as the
  minimum; upgrade tmux, or apply a checksummed layout. (#67)
- **Behavior change:** `Endpoint.new`, `Server.new` and `Server.open` no longer
  need a socket. With no `socket_path:` or `socket_name:`, they pick the socket
  tmux picks when it is given none: the path in `LIBTMUX_SOCKET_PATH`, else the
  name in `LIBTMUX_SOCKET`, else the socket `TMUX` names inside tmux, else
  tmux's default socket. They raised `ArgumentError` before. A program started
  inside tmux that names no socket now reaches that tmux's server; pass
  `socket_name:` or `socket_path:` to keep it off, as a test suite should.
  `Endpoint.from_env` still follows `TMUX` alone. Two edge cases now match
  tmux: an empty `TMUX_TMPDIR` means `/tmp`, where `Endpoint.new(socket_name:)`
  raised, and `Endpoint.from_env` reads `TMUX_TMPDIR` only from the hash it is
  given and ignores a `TMUX` that starts with a comma, where it raised. (#71)

## 0.1.0 (2026-10-25)

No entries for `libtmux`.

## 0.1.0.alpha.3 (2026-10-24)

### libtmux

- Refuse commands that misbehave on one tmux release before they run: named
  buffer deletion and rename below 3.4, raw `break-pane` and colon or period
  names on exact 3.7, raw `split-window -p` on 3.4, and malformed layouts below
  3.4. `Pane#break_out` now works on exact 3.7 and for a sole pane. Refusals
  raise `UnsupportedFeatureError`. (#37)
- Raw `refresh-client -l`, in `Server#run` or a control line, raises
  `UnsupportedFeatureError` below tmux 3.6a. On 3.3a, asking an attached
  terminal for its clipboard stops the server, and on 3.4 through 3.6 the
  server stops when that client leaves before its terminal answers. (#37)
- Snapshots and the daemon identity check no longer fire `after-display-message`
  hooks. (#37)
- Record every tmux release gate in one internal registry and emit it as the
  root `capabilities.json` manifest, which the docs site reads for its
  capability pages. `Window#select_layout` raises `UnsupportedFeatureError`,
  not `ArgumentError`, for a JSON layout below tmux 3.8-rc2. (#37)

## 0.1.0.alpha.2 (2026-10-18)

### libtmux

- Run on tmux 3.8 and tmux master (`next-3.9`). Snapshots decode metadata
  with line feeds, `select_layout` accepts the JSON layouts that 3.8-rc2 and
  later report, and owned servers start on releases that log more at startup.
  (#36)
- **Breaking:** `Server.new` now reads the daemon's tmux release and blocks
  for up to `version_timeout:` seconds (default five), so a socket with no
  daemon raises `TargetNotFoundError` at construction instead of at the first
  command. Read the result with the new `Server#tmux_version`. (#36)

## 0.1.0.alpha.1 (2026-09-20)

### libtmux

- Create sessions, windows and panes; arrange layouts, send text or keys, and
  capture output through Ruby handles. Manage options, hooks, environment
  values and binary buffers. [Quick start](../../README.md#quick-start).
- Start a private tmux server with `LibTmux::Server.start`, or borrow an
  existing socket with `Server.open`. Block exit cleans up owned clients;
  borrowed daemons stay running. [Ownership](../../docs/ownership-errors.md).
- Query immutable snapshots with `where`, `select`, `one`, `one_or_nil` and
  `Enumerable`, without further tmux calls. `WindowLink` addresses a window's
  placement in a session, including repeated links to the same window.
  [Queries](../../examples/list_filter.rb) · [Linked windows](../../examples/window_links.rb).
- Use command deadlines and cancellation tokens, or subscribe to bounded
  control-mode events with explicit overflow and gap reporting.
  [Execution modes](../../docs/modes.md).
