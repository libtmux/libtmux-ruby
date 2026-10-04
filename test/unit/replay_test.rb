# frozen_string_literal: true

require_relative "../test_helper"
require "open3"
require "tmpdir"

class ReplayTest < Minitest::Test
  def test_the_check_runner_prints_a_command_that_reruns_only_the_failure
    Dir.mktmpdir("-libtmux-ruby-replay-", Dir.pwd) do |directory|
      fixture = File.join(directory, "two '$' tests; safely.rb")
      File.write(fixture, <<~'RUBY')
        require "minitest/autorun"
        class ReplayFixture < Minitest::Test
          def test_failure
            assert false, "replay canary in #{ENV.fetch('TMUX_TMPDIR')} using #{ENV.fetch('LIBTMUX_TEST_TMUX')}"
          end

          def test_success
            assert true
          end

          def test_skip
            skip "replay should omit skips"
          end
        end

        class ReplayDecoy < Minitest::Test
          def test_failure
            assert true
          end
        end
      RUBY

      executable = File.join(directory, "custom tmux")
      env = { "SEED" => "321", "LIBTMUX_TEST_TMUX" => executable }
      report, original = Open3.capture2e(env, Gem.ruby, "scripts/check", "unit", fixture)
      refute original.success?
      assert_includes report, "4 runs"
      commands = report.lines.grep(/\AReplay: /)
      assert_equal 1, commands.length, report
      replay = commands.first.delete_prefix("Replay: ")
      repeated, status = Open3.capture2e("/bin/sh", "-c", replay)
      refute status.success?, repeated
      assert_includes repeated, "--seed 321"
      assert_includes repeated, "replay canary"
      refute_includes repeated, "replay canary in #{ENV.fetch("TMUX_TMPDIR")}"
      assert_includes repeated, "using #{executable}"
      assert_includes repeated, "1 runs"
    end
  end
end
