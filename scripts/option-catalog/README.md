# Option catalog generator

This script reads the tmux 3.8 `options_table[]` initializers and hook macros.
It uses `tmux.h` for numeric limits named by the table. The output is
[`option-catalog.json`](../../gems/libtmux/schema/option-catalog.json), shipped
in the core gem and read by `LibTmux::OptionCatalog`.

Use the source at tmux commit `7f2a35ad3321f9ba57a1062ca73b1f3ff26aca53`.
The script checks the SHA-256 of both input files. Pass the local directory
containing these files to regenerate the catalog.

```console
$ bundle exec ruby scripts/option-catalog/generate.rb /path/to/tmux-3.8
```

Verify the generated catalog against the same pin.

```console
$ bundle exec ruby scripts/option-catalog/generate.rb --check /path/to/tmux-3.8
```

When updating the pin, change the release, revision and file hashes together.
Run the generator tests and the native catalog comparison on the new release.
