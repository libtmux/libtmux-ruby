# Changelog

Notable changes to `libtmux-workspace`.

Releases are numbered `0.1.N`, and each release increments `N`. The API is not
settled: pin an exact version to avoid a break.

The gems are released together at one version, so every release has a section
here. Changes that span gems, such as documentation, CI and release tooling, are
in the [main changelog](../../CHANGELOG.md).

## 0.1.5 (unreleased)

## 0.1.5.alpha.3 (2026-12-19)

- Update README workspace examples to reuse `server.snapshot.sessions`. (#213, #231)

## 0.1.5.alpha.2 (2026-12-19)

- No changes.

## 0.1.5.alpha.1 (2026-12-18)

- Migrate `Thread.handle_interrupt` to `LibTmux::Internal::InterruptGuard` and
  conform to StandardRB. (#226)

## 0.1.4.alpha.5 (2026-12-18)

- Use `LibTmux::cancel_token`, `_OutputStream`, and `_Environment` in RBS
  signatures. (#219)

## 0.1.4.alpha.4 (2026-12-18)

- Name positional parameters in
  `gems/libtmux-workspace/sig/libtmux-workspace.rbs`. (#216)

## 0.1.4.alpha.3 (2026-12-06)

No entries for `libtmux-workspace`.

## 0.1.4.alpha.2 (2026-12-06)

No entries for `libtmux-workspace`.

## 0.1.4.alpha.1 (2026-12-06)

No entries for `libtmux-workspace`.

## 0.1.3 (2026-12-05)

- Workspace load errors identify the pane and failed directory check without
  disclosing the resolved path. (#177)
- Workspace directories inherit from the containing session and window. A
  leading tilde expands from the HOME supplied for the workspace. (#179)
- **Behavior change:** a pane written as `pane` or `blank`, or with a
  `shell_command` that is only `pane` or `blank`, is now a pane with nothing to
  run, as in tmuxp's blank-pane example. It was a pane that typed the word
  `pane` or `blank` into its shell.

## 0.1.2 (2026-11-04)

No entries for `libtmux-workspace`.

## 0.1.1 (2026-10-31)

- **Behavior change:** `libtmux-workspace load` and `plan --live` no longer
  need `--socket`. Without it they use the same choice as `Server.new`, so a
  command that failed with status 2 for a missing socket now acts on the
  server tmux would pick. (#71)

## 0.1.0 (2026-10-25)

No entries for `libtmux-workspace`.

## 0.1.0.alpha.3 (2026-10-24)

No entries for `libtmux-workspace`.

## 0.1.0.alpha.2 (2026-10-18)

No entries for `libtmux-workspace`.

## 0.1.0.alpha.1 (2026-09-20)

### libtmux-workspace

- Load YAML or JSON with `LibTmux::Workspace.load` or `.parse`, inspect a
  creation plan, then apply it explicitly. Supports the documented subset of
  tmuxp-style configuration. [Workspace example](../../examples/workspace_apply.rb).
- Validate, plan and load from the `libtmux-workspace` CLI; optionally attach
  or switch an explicit client after creation. `--version` reports the
  installed gem version without reading a configuration or contacting tmux.
  [CLI guide](../../gems/libtmux-workspace/README.md#script-it).
- Inspect partial application through `ApplyError#result`. Optional
  compensation removes only a positively identified new session after
  checking that its windows and panes belong to the apply operation.
  [Failure results](../../gems/libtmux-workspace/README.md#recover-from-a-failed-apply).
