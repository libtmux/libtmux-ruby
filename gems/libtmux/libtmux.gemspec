# frozen_string_literal: true

require_relative "lib/libtmux/version"

Gem::Specification.new do |spec|
  spec.name = "libtmux"
  spec.version = LibTmux::VERSION
  spec.authors = ["libtmux contributors"]
  spec.summary = "Ruby tmux orchestration core"
  spec.description = "Manage tmux sessions, windows and panes with Ruby handles, immutable snapshots and control connections."
  spec.homepage = "https://github.com/libtmux/libtmux-ruby"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3"
  spec.metadata = {
    "source_code_uri" => spec.homepage,
    "changelog_uri" => "#{spec.homepage}/blob/master/gems/libtmux/CHANGELOG.md",
    "documentation_uri" => "https://libtmux.org/en/ruby/v#{spec.version}/"
  }
  spec.require_paths = ["lib"]
  spec.files = %w[
    LICENSE README.md CHANGELOG.md
    assets/logo.svg assets/logo.png
    lib/libtmux.rb
    lib/libtmux/version.rb
    lib/libtmux/tmux_version.rb
    lib/libtmux/support.rb
    lib/libtmux/capabilities.rb
    lib/libtmux/errors.rb
    lib/libtmux/interrupt_guard.rb
    lib/libtmux/server_ops.rb
    lib/libtmux/process.rb
    lib/libtmux/child.rb
    lib/libtmux/endpoint.rb
    lib/libtmux/metadata.rb
    lib/libtmux/selection.rb
    lib/libtmux/entity.rb
    lib/libtmux/server.rb
    lib/libtmux/operations.rb
    lib/libtmux/options.rb
    lib/libtmux/option_catalog.rb
    lib/libtmux/catalog.rb
    lib/libtmux/snapshot.rb
    lib/libtmux/capture.rb
    lib/libtmux/source_query.rb
    lib/libtmux/control.rb
    lib/libtmux/group.rb
    lib/libtmux/owned.rb
    lib/libtmux/socket_readiness.rb
    lib/libtmux/terminal.rb
    lib/libtmux/text_wait.rb
    lib/libtmux/program.rb
    libexec/program_child.rb
    lib/libtmux/criteria.rb
    lib/libtmux/process_wait.rb
    lib/libtmux/native_guard.rb
    sig/libtmux.rbs
    sig/criteria.rbs
    sig/operations.rbs
    sig/option_catalog.rbs
    sig/snapshot.rbs
    sig/control.rbs
    sig/group.rbs
    sig/owned.rbs
    sig/terminal.rbs
    sig/program.rbs
    sig/fields.rbs
    schema/where-v1.json
    schema/option-catalog.json
  ]
  spec.add_dependency "json", ">= 3.0.2", "< 4"
  spec.add_dependency "tmpdir", "~> 0.3"
  spec.add_dependency "securerandom", "~> 0.4"
  spec.add_dependency "fiddle", "~> 1.1"
  spec.add_dependency "io-console", "~> 0.8"
end
