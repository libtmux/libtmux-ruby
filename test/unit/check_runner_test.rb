# frozen_string_literal: true

require_relative "../test_helper"
require "open3"
require "tmpdir"

class CheckRunnerTest < Minitest::Test
  SCRIPT = File.expand_path("../../scripts/check", __dir__)

  def test_parallel_run_merges_summaries_uses_separate_sandboxes_and_preserves_replay
    Dir.mktmpdir("libtmux-ruby-check-parallel-") do |directory|
      first = File.join(directory, "first_test.rb")
      second = File.join(directory, "second_test.rb")
      sandboxes = File.join(directory, "sandboxes.txt")
      File.write(first, <<~RUBY)
        require "minitest/autorun"
        class FirstParallelTest < Minitest::Test
          def test_records_sandbox
            File.open(#{sandboxes.inspect}, "a") { |file| file.puts(ENV.fetch("TMUX_TMPDIR")) }
            assert true
          end
        end
      RUBY
      File.write(second, <<~RUBY)
        require "minitest/autorun"
        class SecondParallelTest < Minitest::Test
          def test_records_sandbox_and_passes
            File.open(#{sandboxes.inspect}, "a") { |file| file.puts(ENV.fetch("TMUX_TMPDIR")) }
            assert true
          end
        end
      RUBY

      env = {"LIBTMUX_TEST_JOBS" => "2"}
      output, status = Open3.capture2e(env, Gem.ruby, SCRIPT, "unit", first, second)
      assert status.success?, output
      summaries = output.scan(/^(\d+) runs, (\d+) assertions, (\d+) failures, (\d+) errors, (\d+) skips$/)
      assert_equal [["2", "2", "0", "0", "0"]], summaries, output
      recorded = File.readlines(sandboxes, chomp: true)
      assert_equal 2, recorded.length
      assert_equal 2, recorded.uniq.length, "workers shared a sandbox: #{recorded.inspect}"
      recorded.each { |dir| refute_equal ENV.fetch("TMUX_TMPDIR"), dir }

      File.write(second, <<~'RUBY')
        require "minitest/autorun"
        class SecondParallelTest < Minitest::Test
          def test_fails_in_worker
            assert false, "parallel failure"
          end
        end
      RUBY

      failed_output, failed_status = Open3.capture2e(env, Gem.ruby, SCRIPT, "unit", first, second)
      refute failed_status.success?, failed_output
      assert_equal [["2", "2", "1", "0", "0"]],
        failed_output.scan(/^(\d+) runs, (\d+) assertions, (\d+) failures, (\d+) errors, (\d+) skips$/),
        failed_output
      assert_equal 1, failed_output.lines.grep(/\AReplay: /).length, failed_output
    end
  end

  def test_invalid_jobs_env_is_refused
    output, status = Open3.capture2e({"LIBTMUX_TEST_JOBS" => "0"}, Gem.ruby, SCRIPT, "unit", __FILE__)
    refute status.success?, output
    assert_includes output, "LIBTMUX_TEST_JOBS must be a positive integer"
  end
end
