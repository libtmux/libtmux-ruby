# Changelog

Notable changes to `libtmux-mcp`.

Releases are numbered `0.1.N`, and each release increments `N`. The API is not
settled: pin an exact version to avoid a break.

The gems are released together at one version, so every release has a section
here. Changes that span gems, such as documentation, CI and release tooling, are
in the [main changelog](../../CHANGELOG.md).

## 0.1.5 (unreleased)

## 0.1.5.alpha.3 (2026-12-19)

- Read `/proc/self/status` via libc `read` in `MCP::ProcessIdentity` to avoid
  Ruby 4.0's `IO::Buffer` warning under `Async`, route `with_bound_endpoint`
  through `LibTmux::Internal::ServerOps`, and add `_Cancellation` RBS typing on
  `Application`. (#213, #231)

## 0.1.5.alpha.2 (2026-12-19)

- No changes.

## 0.1.5.alpha.1 (2026-12-18)

- Migrate `Thread.handle_interrupt` to `LibTmux::Internal::InterruptGuard`,
  route shared `Server` helper calls through `LibTmux::Internal::ServerOps`,
  and conform to StandardRB. (#226)
- Wait event-driven on a `pidfd_open` descriptor (on Linux) in
  `MCP::CLI#stop_started_server` so the started daemon has exited before exit.
  (#224)
- Remove unused `error` binding in `MCP::Enrollment#guard`. (#224)

## 0.1.4.alpha.5 (2026-12-18)

- Tighten `CLI.run` output and environment RBS types (`_OutputStream`,
  `_Environment`) and drop `keyword_init: true` from `StdioTransport` structs.
  (#219)

## 0.1.4.alpha.4 (2026-12-18)

- Name positional parameters in `gems/libtmux-mcp/sig/*.rbs`. (#216)

## 0.1.4.alpha.3 (2026-12-06)

No entries for `libtmux-mcp`.

## 0.1.4.alpha.2 (2026-12-06)

No entries for `libtmux-mcp`.

## 0.1.4.alpha.1 (2026-12-06)

No entries for `libtmux-mcp`.

## 0.1.3 (2026-12-05)

- MCP snapshot errors identify the invalid input field so clients can correct
  and resubmit the request. (#183)
- `tools/list` states each tool's toolset, process reach and tmux effects under
  `_meta["com.git-pull.libtmux-mcp/capability"]`, so a client, and libtmux.org,
  can show how far a tool reaches without inferring it from its name.
  `tmux_capabilities`, `tmux_snapshot`, `tmux_capture` and `tmux_wait` are
  `inspect`, `tmux_create`, `tmux_send` and `tmux_run` are `execute`, and
  `tmux_close` is `teardown`. The annotations are unchanged. (#133)
- `libtmux-mcp --start-session NAME` starts a tmux server on the chosen socket
  when none answers there, with an empty configuration and a session named
  `NAME`, and stops it at exit. `--keep` leaves it running. A server that
  answers is borrowed as before, and without the option the server still never
  starts one, so the quick start no longer needs a `tmux new-session` command.
  (#113)

## 0.1.2 (2026-11-04)

No entries for `libtmux-mcp`.

## 0.1.1 (2026-10-31)

- **Behavior change:** `libtmux-mcp` no longer needs `--socket` or
  `--socket-name`, and still refuses both together. Without a flag it serves
  the same choice as `Server.new`, so start it with `--socket-name` or
  `LIBTMUX_SOCKET` when an agent needs a server of its own. (#71)

## 0.1.0 (2026-10-25)

No entries for `libtmux-mcp`.

## 0.1.0.alpha.3 (2026-10-24)

### libtmux-mcp

- `tmux_wait` with `screen_contains` polls the pane screen on tmux older than
  3.7 instead of attaching a control client, and uses control events from
  3.7. (#37)
- `tmux_wait` with `screen_contains` joins wrapped rows, so text that the pane
  width split across rows now matches. (#37)
- `tmux_wait` fails with the new `pane_died` code, `delivery: observed` and
  the last rows read in `error.capture`, when the pane or its tmux server ends
  before the text appears. That case used to return `stale_target`, or
  `observation_lost` after a killed server. A control stream that ends while
  the pane lives, such as after a detach, returns `observation_lost` instead
  of raising `NoMethodError`. (#37)

## 0.1.0.alpha.2 (2026-10-18)

### libtmux-mcp

- `libtmux-mcp` reports an unsupported tmux daemon as refused to start,
  before any session exists. If the daemon changes while the server runs, a
  tool call returns an `unsupported` result with `delivery: not_sent` and a
  fixed line that names the floor and the remedy. (#36)
- Declare object roots in tool output schemas so clients using the
  2025-11-25 protocol accept the `tools/list` response with MCP SDK 1.5.1.

## 0.1.0.alpha.1 (2026-09-20)

### libtmux-mcp

- Serve an explicit tmux endpoint over MCP stdio with `libtmux-mcp`, or embed
  `Application` and `StdioTransport` in Ruby. Capability discovery and snapshot
  queries are enabled by default. [Server setup](../../gems/libtmux-mcp/README.md#quick-start).
- Opt into screen captures, event-driven waits, creation, input and close
  tools. Snapshot cursors page one retained capture; resources expose metadata
  and pane screens. [Protocol example](../../examples/mcp_protocol.rb).
- Run scripts through `tmux_run` after explicitly enabling the tool and
  enrolling a zsh shell. Results distinguish stdout, stderr and observed
  completion. [Shell enrollment](../../gems/libtmux-mcp/README.md#run-a-script-in-a-pane).
