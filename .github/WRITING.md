# Writing

Repository-specific rules for documentation, YARD and source comments,
changelogs, release notes, and commits in `libtmux-ruby`. Organization-wide
voice, CommonMark wrapping, and commit conventions live in
[libtmux/.github `WRITING.md`](https://github.com/libtmux/.github/blob/main/WRITING.md);
development workflow and gates live in [CONTRIBUTING.md](CONTRIBUTING.md).

## Terminology and API documentation

Use literal identifiers and consistent domain nouns: Ruby, `libtmux`, tmux
(lowercase everywhere; rewrite a sentence rather than capitalizing it), server,
session, window, and pane.

Document what exists in this port. Distinguish a bootstrap, an implemented
capability, a tested capability, and a published release; do not copy
compatibility promises, installation commands, or gem names from another port
without evidence. A performance claim requires a measurement and a command that
reproduces it.

Public API documentation uses YARD Markdown paired with RBS declarations in
`gems/*/sig`. `scripts/docs/docs` renders YARD with `--markup markdown
--markup-provider yard` and treats any `[warn]` or `[error]` as a failure;
`scripts/types --check` audits RBS coverage, source links, and behavioral
mappings.

Describe what callers rely on beyond the RBS signature: inputs, defaults, empty
values, ownership, mutation, ordering, blocking, concurrency, and raised errors.
Do not repeat a signature in prose or invent removal versions. Error messages
name the failed operation, the concrete cause, and a useful next action when one
exists; CLI `--help` states option semantics and defaults.

## README shape

Both the root `README.md` and each gem's `README.md` are built to be scanned:

- Open with the logo block, a centered `#` title, a short pitch linking core
  APIs, and four badges in fixed order (CI, RubyGems version, `libtmux.org`, MIT
  license), followed by `gem install` and the Ruby and tmux 3.3a runtime floors
  ahead of `## Quick start`. Link only pages that return HTTP 200.
- Make each `##` heading a task in the reader's words, and each `###` heading a
  linked API name, a colon, and its job in plain words, such as
  ``### [`Server#snapshot`][server-snapshot]: one read, many queries``, linking
  its page on `libtmux.org`.
- Under each `###` heading, give a line or two linking sibling APIs, a
  self-contained example starting with its `require` calls, what it prints, at
  most one short note, and a `More:` link to the guide.
- Keep paragraphs to three lines or fewer. Omit feature inventories, patch
  versions, CI matrices, host details, and check boilerplate.
- Link every API, MCP tool, and command named in prose via reference-style links
  at the foot of the file; keep links out of code fences.
- Start a private tmux server in each example with `Server.start` rather than
  shell `tmux` setup or cleanup. Every `ruby`, `yaml`, and `json` block in a
  checked document comes from `examples/` via `<!-- example: id -->` markers
  registered in `examples/manifest.json` (`scripts/examples/examples --check`).
- Show `Server#snapshot`, `Server#explain_panes`, `Server#run_group`, and
  `Server#open_control`, each under its own heading with a tested example.
- Keep the `Gem | Require | Use it for` table in `## Packages`, then give each
  gem a `###` heading linking its GitHub directory, one summary line, and links
  to its API reference, guides, and RubyGems.
- Close with short bold-lead bullets under `## What it leaves out` and
  `## Support and status`, followed by a compact documentation and policy link
  row and the [libtmux.org](https://libtmux.org/) family line.

## Source comments and code blocks

Keep source comments only for non-obvious invariants, protocol constraints,
platform quirks, upstream workarounds, or ordering requirements, in one or two
lines. Omit narration of surrounding code, duplicated counts or defaults, and
history recorded by Git. Preserve tool directives and markers such as
`# frozen_string_literal: true` and `# docs:begin` / `# docs:end`.

### Code blocks

Code blocks are paste-and-run units enforced by
`test/unit/readme_blocks_test.rb` and
`test/integration/readme_commands_test.rb`:

- Put one command per `console` block, prefixed with `$ `, and put explanations
  in prose above the fence rather than comments inside it.
- Split long commands with `\`, one flag or flag-value pair per continuation
  line, with positional arguments last.
- Tag source fences with their language and wrap displayed code lines within 80
  columns.

## Examples

<!-- shared:examples -->

An example is code written for a reader: a program under `examples/`, code in
a doc comment or docstring, and every fenced block in a README or docs page.
Shell blocks also follow [Code blocks](#code-blocks).

The text between the shared markers is the same in every libtmux port.
Change it in all of them together.

### Width

- **Examples stay within 80 columns.** They render in fixed-width boxes that
  scroll sideways, and 80 columns fits a libtmux.org code block in a
  laptop-width window. Comments inside examples wrap at 80 too.
- **The width check enforces it.** It reads the tracked files that
  `.github/example-width.toml` names and fails on a wider line. It measures
  the whole source line, so code in a doc comment counts its indent and
  comment marker. It skips output (a fence tagged `text`, and what a
  `console` block prints), hidden setup lines, and a line that is only a URL;
  an untagged fence counts as code.
- **A line that must stay wider is listed there with its reason.** An entry
  that no longer matches a line fails the check, so no stale entry stays.
- **The formatter's width is the hard limit for all other source.** Example
  directories set their formatter to 80 where the formatter takes a width.

### Reaching 80

- **Change the code, not the line breaks.** A formatter rejoins any line that
  fits its width. Name a sub-expression, use a short example name, hide setup
  the reader does not need, or print less.
- **Break at the outermost level when a break is still needed:** after an
  opening parenthesis with one argument per line, one call per line in a
  chain, one field per line in a literal.
- **Put a comment on its own line above the code it explains.** Never trail
  one after code in an example, unless the repository's example runner reads
  it there, as with an assertion marker.
- **Break a long string at a word boundary,** never inside a tmux format
  (`#{...}`) or an escape sequence; the joined text stays the same.
- **Continue a long command in a `console` block the way its shell does:**
  `\` after a `$ ` prompt, a backtick after `PS> `, one flag per continuation
  line.

### What never breaks

- **Output a test compares.** Wrapping it changes what the test expects.
- **A block copied from a source file.** Fix the width in the source and run
  the sync command; never edit the copy.
- **Marker lines and URLs,** which tools and readers take whole.

<!-- /shared:examples -->

### In this repository

- **Hard limit:** Syntax Tree formats Ruby examples at 80 columns. Run
  `bundle exec scripts/format --check` to check the format. The shared
  width action checks the files listed in `.github/example-width.toml`.
- **Not formatted:** Markdown fences, Ruby comments, and YAML example
  files still count toward the width limit.
- **Runs, compiles, exempt:** An `<!-- example: ID -->` marker names a
  source in `examples/manifest.json`. The excerpt copies the whole source
  or a named `# docs:begin NAME` region. Run
  `scripts/examples/examples --check` to verify copied excerpts. The
  installed-gem tests run the Ruby programs. Console and output fences
  use no marker.
- **Compared output and copied blocks:** Keep expected output verbatim.
  Edit the source and run `bundle exec scripts/format` to refresh excerpts
  and API source links.

Bad, over 80:

```ruby
script =
  'printf "%s:%s" "$EXAMPLE_CONTEXT" "$TMUX_PANE"; printf "\\000\\377" >&2; exit 9'
```

Good, each command has its own line:

```ruby
script = [
  'printf "%s:%s" "$EXAMPLE_CONTEXT" "$TMUX_PANE"',
  'printf "\\000\\377" >&2',
  "exit 9"
].join("; ")
```

## Commits, changelogs, and releases

Follow the scoped commit and pull request rules in
[libtmux/.github `WRITING.md`](https://github.com/libtmux/.github/blob/main/WRITING.md#commits-and-pull-requests)
(`Scope(type[detail]): Concise description`, imperative subject <= 50
characters, `why:` and `what:` body lines <= 72 characters, no emoji,
attribution trailers, or pull request numbers in ordinary commits). Agent
guidance may use `ai(rules[AGENTS])`, and a single configuration file change may
use `filename: Description`.

Each published gem keeps its own changelog (`gems/libtmux/CHANGELOG.md` and
likewise for `libtmux-async`, `libtmux-mcp`, and `libtmux-workspace`) for
changes to that gem. Root `CHANGELOG.md` holds cross-gem, documentation, CI, and
release-tooling changes plus whole-release notes. Every entry lives in exactly
one file under its unreleased heading, using relative `../../` repository links
inside gem changelogs. All four gems share one `0.1.N` version; when a release
has no entries for a gem, write ``No entries for `libtmux-mcp`.`` under its
heading (`test/unit/changelog_test.rb`).
