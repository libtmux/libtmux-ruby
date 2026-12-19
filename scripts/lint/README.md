# lint

Formats and lints the Ruby gems and scripts with [Standard](https://github.com/standardrb/standard),
RuboCop with a fixed rule set. `scripts/check mid` and `scripts/check outer` run
it over every Ruby file under `gems/` and `scripts/`, found by extension or
shebang via `RubyScripts.lint_targets`.

`.standard.yml` holds the only exceptions: `scripts/bench` and the
interrupt-deferred cleanup files that rescue `Exception`, plus
`stdio_transport.rb`'s private `RequestExpired`/`WriteExpired` deadline signals.
Inline `standard:disable` and `rubocop:disable` directives are not used.

```console
$ bundle exec scripts/lint/lint
```

Name files to check only those. The exit status is Standard's, so a violation
fails `scripts/check`. `bundle exec standardrb --fix` rewrites the safe ones.

## Tests

```console
$ bundle exec scripts/check unit scripts/lint/tests/lint_test.rb
```

The tests pass the repository's gems and scripts and a clean file, and require a
file with a violation to fail and name its rule.
