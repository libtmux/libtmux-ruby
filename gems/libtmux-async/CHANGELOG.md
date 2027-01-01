# Changelog

Notable changes to `libtmux-async`.

Releases are numbered `0.1.N`, and each release increments `N`. The API is not
settled: pin an exact version to avoid a break.

The gems are released together at one version, so every release has a section
here. Changes that span gems, such as documentation, CI and release tooling, are
in the [main changelog](../../CHANGELOG.md).

## 0.1.5 (unreleased)

- A command whose task is cancelled while its I/O tasks start, after its
  tmux client has already exited, raises `Cancelled` at once. It waited the
  drain timeout, 0.5 seconds by default, and then raised `DeadlineExceeded`
  with `phase: :drain` before. A `close` of the scope cancels its commands
  this way, so the `close` was held for that time too. (#259)
- The changes to terminal programs in the
  [`libtmux` changelog](../libtmux/CHANGELOG.md#015-unreleased) apply to
  `LibTmux::Async.start_program` and `LibTmux::Async.run_program` as well.
  (#259)

## 0.1.5.alpha.3 (2026-12-19)

- No changes.

## 0.1.5.alpha.2 (2026-12-19)

- No changes.

## 0.1.5.alpha.1 (2026-12-18)

- Migrate `Thread.handle_interrupt` to `LibTmux::Internal::InterruptGuard` and
  conform to StandardRB, preserving `StopIteration` propagation in
  `Async::ControlSubscription#next`. (#226)

## 0.1.4.alpha.5 (2026-12-18)

- Use `LibTmux::cancel_token` and `LibTmux::target_ref` in RBS signatures and
  drop `keyword_init: true` from `Scope::Request`. (#219)

## 0.1.4.alpha.4 (2026-12-18)

- Name positional parameters in `gems/libtmux-async/sig/libtmux-async.rbs`.
  (#216)
- Reject unexpected blocks on `LibTmux::Async::Server#run`, add redacted
  `LibTmux::Async::Server#inspect`, and accept matching handles or snapshot
  records in `open_control(session:)`. (#214)

## 0.1.4.alpha.3 (2026-12-06)

No entries for `libtmux-async`.

## 0.1.4.alpha.2 (2026-12-06)

No entries for `libtmux-async`.

## 0.1.4.alpha.1 (2026-12-06)

No entries for `libtmux-async`.

## 0.1.3 (2026-12-05)

No entries for `libtmux-async`.

## 0.1.2 (2026-11-04)

No entries for `libtmux-async`.

## 0.1.1 (2026-10-31)

No entries for `libtmux-async`.

## 0.1.0 (2026-10-25)

No entries for `libtmux-async`.

## 0.1.0.alpha.3 (2026-10-24)

### libtmux-async

- `ControlSubscription#next` ends the stream with `StopIteration`. It used to
  return `nil` at the end of a stream, because `Kernel#loop` swallowed the
  exception. (#37)

## 0.1.0.alpha.2 (2026-10-18)

No entries for `libtmux-async`.

## 0.1.0.alpha.1 (2026-09-20)

### libtmux-async

- Run commands concurrently inside an application-owned Async task with
  `LibTmux::Async.open`. `Scope#map` bounds concurrency and returns results
  in input order. [Concurrent capture](../../examples/async_cancel.rb).
- Use Async control connections and event subscriptions. Scope exit retires
  owned clients and tasks while preserving the borrowed daemon.
  [Async guide](../../gems/libtmux-async/README.md).
