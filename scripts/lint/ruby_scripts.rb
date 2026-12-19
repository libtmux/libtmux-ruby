# frozen_string_literal: true

# Finds the Ruby scripts under scripts/ by extension or shebang, so a new one
# needs no entry in scripts/check or scripts/lint/lint.
module RubyScripts
  SHEBANG = "#!/usr/bin/env ruby"

  def self.find(root)
    Dir.chdir(root) do
      Dir["scripts/**/*"].select do |path|
        File.file?(path) && (path.end_with?(".rb") || File.open(path, &:gets).to_s.start_with?(SHEBANG))
      end.sort
    end
  end

  def self.lint_targets(root)
    Dir.chdir(root) do
      gem_files = Dir["gems/**/*.rb", "gems/**/*.gemspec", "gems/*/exe/*", "gems/*/libexec/*"].select do |path|
        File.file?(path) && (path.end_with?(".rb", ".gemspec") || File.open(path, &:gets).to_s.start_with?(SHEBANG))
      end
      (find(root) + gem_files).uniq.sort
    end
  end
end
