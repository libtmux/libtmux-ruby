# frozen_string_literal: true

require_relative "lib/libtmux/workspace/version"

Gem::Specification.new do |spec|
  spec.name = "libtmux-workspace"
  spec.version = LibTmux::Workspace::VERSION
  spec.authors = ["libtmux contributors"]
  spec.summary = "Data-only workspace consumer package for libtmux"
  spec.description =
    "Validate YAML or JSON workspace configurations, inspect creation plans and apply them to tmux."
  spec.homepage = "https://github.com/libtmux/libtmux-ruby"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3"
  spec.metadata = {
    "source_code_uri" => spec.homepage,
    "changelog_uri" => "#{spec.homepage}/blob/master/gems/libtmux-workspace/CHANGELOG.md",
    "documentation_uri" => "https://libtmux.org/en/ruby/v#{spec.version}/workspace/"
  }
  spec.require_paths = ["lib"]
  spec.bindir = "exe"
  spec.executables = ["libtmux-workspace"]
  spec.files = %w[
    LICENSE
    README.md
    CHANGELOG.md
    assets/logo.svg
    assets/logo.png
    exe/libtmux-workspace
    lib/libtmux/workspace.rb
    lib/libtmux/workspace/apply.rb
    lib/libtmux/workspace/cli.rb
    lib/libtmux/workspace/document.rb
    lib/libtmux/workspace/normalizer.rb
    lib/libtmux/workspace/plan.rb
    lib/libtmux/workspace/version.rb
    sig/libtmux-workspace.rbs
  ]
  spec.add_dependency "libtmux", "= #{spec.version}"
  spec.add_dependency "json", ">= 3.0.2", "< 4"
  spec.add_dependency "psych", ">= 5.5.0", "< 6"
end
