# frozen_string_literal: true

require "minitest"
require "shellwords"

module LibTmuxTest
  class ReplayReporter < Minitest::Reporter
    def self.minitest_plugin_init(options)
      Minitest.reporter << new(options.fetch(:io), options)
    end

    def initialize(io, options)
      super
      @failed = []
    end

    def record(result)
      @failed << result unless result.passed? || result.skipped?
    end

    def report
      @failed.each do |result|
        file = result.source_location.first
        next unless File.file?(file)

        file = file.delete_prefix("#{Dir.pwd}/")
        name = Regexp.escape("#{result.class_name}##{result.name}")
        tmux = ENV.fetch("LIBTMUX_TEST_TMUX", "tmux")
        command = [
          "env",
          "-u",
          Sandbox::MARKER,
          "LIBTMUX_TEST_TMUX=#{tmux}",
          Gem.ruby,
          "-rbundler/setup",
          "-Itest",
          "-rsupport/sandbox",
          "--",
          file,
          "--seed",
          options.fetch(:seed).to_s,
          "--name",
          "/\\A#{name}\\z/"
        ]
        io.puts("Replay: #{Shellwords.join(command)}")
      end
    end
  end
end

Minitest.register_plugin(LibTmuxTest::ReplayReporter)
