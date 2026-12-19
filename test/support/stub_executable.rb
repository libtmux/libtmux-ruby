# frozen_string_literal: true

require "rbconfig"

module LibTmuxTest
  # A Ruby program that a test writes where it would otherwise write a shell
  # script, to stand in for tmux or to launch another program. The
  # interpreter skips RubyGems and RUBYOPT, which would otherwise load
  # Bundler into every start, so a stand-in answers well inside the deadlines
  # the tests give a real tmux.
  module StubExecutable
    SHEBANG = "#!#{RbConfig.ruby} --disable=gems,rubyopt"

    # Writes the owner-executable script at path and returns path. Each keyword
    # becomes a string constant the body can use, so a test passes paths in
    # without quoting them into source.
    def self.write(path, body, **constants)
      prelude = constants.map { |name, value| "#{name} = #{value.to_s.dump}\n" }.join
      File.write(path, "#{SHEBANG}\n#{prelude}#{body}", perm: 0o700)
      path
    end

    # Resolves past symlink-dispatched shim managers (mise/asdf/rtx) only when
    # a non-shim tmux binary on PATH reports the exact same -V version line.
    def self.resolve_tmux(path)
      resolved = File.realpath(path)
      return path unless %w[mise asdf rtx].include?(File.basename(resolved))

      expected_version = IO.popen([path, "-V"], &:read).strip
      ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |directory|
        candidate = File.join(directory, "tmux")
        next unless File.file?(candidate) && File.executable?(candidate)
        next if File.realpath(candidate) == resolved
        next unless IO.popen([candidate, "-V"], &:read).strip == expected_version

        return candidate
      end
      raise "no non-shim tmux matching #{expected_version.inspect} found on PATH"
    end
  end
end
