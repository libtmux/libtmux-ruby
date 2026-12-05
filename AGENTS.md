# Agent instructions

Follow the existing project conventions and keep changes scoped to the
requested work.

## Change discipline

- Make the smallest coherent change that solves the verified problem. Keep
  unrelated cleanup out of it.
- Reuse an existing file, helper, API, or test before adding a new one.
- Keep new APIs private until a caller outside the library needs them.
- Add a file for a distinct responsibility or independent reuse, not a
  single-use helper or a one-line re-export.
- Add tests for critical behavior. Show that a new regression test fails for
  the intended reason before relying on its passing result.
- Verify claims against the checked-out source and the commands actually run.
- Prefer `rg`, `ag`, and `fd` for discovery.

## Which policy applies

- Design, planning, and pull request review decisions: [REVIEW.md](REVIEW.md)
- Setup, testing, tmux isolation, and pull requests:
  [.github/CONTRIBUTING.md](.github/CONTRIBUTING.md).
- Documentation, user-facing text, comments, and commit messages:
  [.github/WRITING.md](.github/WRITING.md).
- Support scripts: what may stay, their language, layout and checks:
  [.github/SCRIPTS.md](.github/SCRIPTS.md).

Each guide is the single home for its subject. `CLAUDE.md` is a relative
symlink to this file; keep the instructions here.

## Merging pull requests

Use a descriptive subject ending in the actual PR number: `Title (#PRNUM)`.
Follow it with `what:` and `why:` sections describing the change and its
reason. Never use the default `Merge pull request ... from ...` subject.

Pass the subject and body explicitly to the merge command. Read back the
resulting commit message before starting another merge.
