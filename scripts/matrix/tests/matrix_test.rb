# frozen_string_literal: true

require_relative "../../../test/test_helper"
require_relative "../../../test/support/stub_executable"
require "json"
require "open3"
require "tmpdir"

load File.expand_path("../matrix", __dir__)

class MatrixTest < Minitest::Test
  def test_plan_preserves_all_required_cells_and_cannot_claim_missing_cells_pass
    path = File.expand_path("../matrix", __dir__)
    assert File.file?(path), "required compatibility matrix runner is missing"
    output, error, status = Open3.capture3(Gem.ruby, path, "--plan")
    assert status.success?, error
    report = JSON.parse(output)
    expected = %w[os ruby tmux].map { |key| report.fetch("cells").map { |cell| cell.fetch(key) }.uniq.length }.reduce(:*)
    assert_equal expected, report.fetch("cells").length
    assert_equal expected, report.fetch("cells").map { |cell| cell.fetch("id") }.uniq.length
    assert_equal "PARTIAL", report.fetch("status")
    assert report.fetch("cells").all? { |cell| cell.fetch("status") == "UNVERIFIED" }
    assert_equal CIManifest.supported(CIManifest.load), report.fetch("cells").map { |cell| cell.fetch("tmux") }.uniq
    assert_equal CIManifest.rubies(CIManifest.load), report.fetch("cells").map { |cell| cell.fetch("ruby") }.uniq
    assert_equal ["linux"], report.fetch("cells").map { |cell| cell.fetch("os") }.uniq
    assert_equal ["positive_native_identity"], report.fetch("cells").map { |cell| cell["process_bound_mcp"] }.uniq
    output, _, status = Open3.capture3(Gem.ruby, path, "--require-all")
    refute status.success?
    assert_equal "PARTIAL", JSON.parse(output).fetch("status")
  end

  def test_a_cell_runs_in_the_sandbox_it_is_given_not_the_selectors_of_the_saved_environment
    selectors = {"TMUX" => "/decoy/server,1,0", "TMUX_PANE" => "%9", "LIBTMUX_SOCKET" => "decoy-name",
                 "LIBTMUX_SOCKET_PATH" => "/decoy/path", "PATH" => "/usr/bin"}
    ["/decoy/tmpdir", nil].each do |tmpdir|
      saved = tmpdir ? selectors.merge("TMUX_TMPDIR" => tmpdir) : selectors
      environment = CompatibilityMatrix.cell_environment(saved, "/opt/ruby/bin/ruby", "/opt/tmux/bin/tmux", "/tmp/lt-rb-cell")
      %w[TMUX TMUX_PANE LIBTMUX_SOCKET LIBTMUX_SOCKET_PATH].each do |name|
        assert environment.key?(name) && environment[name].nil?, name
      end
      assert_equal "/tmp/lt-rb-cell", environment.fetch("TMUX_TMPDIR")
      assert_equal "/tmp/lt-rb-cell", environment.fetch(LibTmuxTest::Sandbox::MARKER)
      assert_equal "/opt/tmux/bin/tmux", environment.fetch("LIBTMUX_TEST_TMUX")
    end
  end

  # The cell's tmux is a script that answers -V and logs the rest of its
  # arguments. The cell's Ruby logs the TMUX_TMPDIR it was given, prints three
  # clean suite summaries and, when told to, leaves a socket behind.
  def test_a_server_a_cell_leaves_fails_that_cell_and_is_stopped_with_that_cells_tmux
    skip "the matrix runs on Linux only" unless RUBY_PLATFORM.include?("linux")
    cell = CompatibilityMatrix.cells.find { |item| item.fetch("id") == "linux/4.0.7/3.7c" }
    parent = ENV.fetch("TMUX_TMPDIR")
    [false, true].each do |leaks|
      Dir.mktmpdir("libtmux-ruby-matrix-") do |directory|
        ruby, tmux, tmuxes, sandboxes = fake_toolchain(directory, leaks)
        result = CompatibilityMatrix.execute(cell, {"4.0.7" => ruby}, {"3.7c" => tmux}, directory)
        sandbox = File.read(sandboxes).lines.map(&:chomp).last
        assert_equal 0, result.fetch("exit_status")
        refute_equal parent, sandbox, "the cell joined this process's sandbox"
        assert_includes sandbox, "/lt-rb-"
        refute File.exist?(sandbox)
        if leaks
          assert_equal "FAIL", result.fetch("status")
          assert_equal ["custom.sock"], result.fetch("leaked_sockets")
          assert_empty result.fetch("answering_sockets")
          assert_equal ["-S #{sandbox}/custom.sock kill-server"], File.read(tmuxes).lines.map(&:chomp).grep(/kill-server/)
        else
          assert_equal "PASS", result.fetch("status")
          refute result.key?("leaked_sockets")
          refute_includes File.read(tmuxes), "kill-server"
        end
      end
    end
  end

  def test_merge_rejects_pass_labels_without_executed_suite_evidence
    Dir.mktmpdir("libtmux-ruby-matrix-") do |directory|
      report = {"source_digest" => CompatibilityMatrix.digest,
                "cells" => CompatibilityMatrix.cells.map { |cell| cell.merge("status" => "PASS") }}
      File.write(File.join(directory, "matrix.json"), JSON.generate(report))
      result = nil
      output, = capture_io do
        result = CompatibilityMatrix.run(["--merge", directory, "--output", File.join(directory, "result")])
      end
      assert_equal 1, result
      combined = JSON.parse(output)
      assert_equal "PARTIAL", combined.fetch("status")
      assert combined.fetch("cells").all? { |cell| cell.fetch("status") == "INVALID_EVIDENCE" }

      report.fetch("cells").each do |cell|
        cell.merge!("exit_status" => 0, "observed_ruby" => cell.fetch("ruby"), "observed_tmux" => "tmux #{cell.fetch("tmux")}",
          "ruby_sha256" => "a" * 64, "tmux_sha256" => "b" * 64, "whole_monotonic_seconds" => 1.0,
          "suites" => Array.new(3) { {"tests" => 1, "assertions" => 1, "failures" => 0, "errors" => 0, "skips" => 0} })
      end
      File.delete(File.join(directory, "result/matrix.json"))
      File.write(File.join(directory, "matrix.json"), JSON.generate(report))
      output, = capture_io do
        result = CompatibilityMatrix.run(["--merge", directory, "--output", File.join(directory, "result")])
      end
      assert_equal 0, result
      assert_equal "PASS", JSON.parse(output).fetch("status")

      evidence = report.fetch("cells").first
      expected_contract = evidence["process_bound_mcp"]
      evidence["process_bound_mcp"] = "structured_unsupported_not_sent"
      File.delete(File.join(directory, "result/matrix.json"))
      File.write(File.join(directory, "matrix.json"), JSON.generate(report))
      output, = capture_io do
        result = CompatibilityMatrix.run(["--merge", directory, "--output", File.join(directory, "result")])
      end
      assert_equal 1, result
      assert_equal "INVALID_EVIDENCE", JSON.parse(output).fetch("cells").first.fetch("status")
      evidence["process_bound_mcp"] = expected_contract

      report.fetch("cells").first.fetch("suites").first["skips"] = 1
      File.delete(File.join(directory, "result/matrix.json"))
      File.write(File.join(directory, "matrix.json"), JSON.generate(report))
      output, = capture_io do
        result = CompatibilityMatrix.run(["--merge", directory, "--output", File.join(directory, "result")])
      end
      assert_equal 1, result
      assert_equal "INVALID_EVIDENCE", JSON.parse(output).fetch("cells").first.fetch("status")
    end
  end

  def test_only_limits_the_required_cells_and_still_rejects_the_rest
    ids = CompatibilityMatrix.cells.map { |cell| cell.fetch("id") }
    chosen = [ids.first, ids.last]
    Dir.mktmpdir("libtmux-ruby-matrix-") do |directory|
      passing = CompatibilityMatrix.cells.select { |cell| chosen.include?(cell.fetch("id")) }.map do |cell|
        cell.merge("status" => "PASS", "exit_status" => 0, "observed_ruby" => cell.fetch("ruby"), "observed_tmux" => "tmux #{cell.fetch("tmux")}",
          "ruby_sha256" => "a" * 64, "tmux_sha256" => "b" * 64, "whole_monotonic_seconds" => 1.0,
          "suites" => Array.new(3) { {"tests" => 1, "assertions" => 1, "failures" => 0, "errors" => 0, "skips" => 0} })
      end
      File.write(File.join(directory, "matrix.json"), JSON.generate("source_digest" => CompatibilityMatrix.digest, "cells" => passing))
      merge = lambda do |*extra|
        status = nil
        output, = capture_io { status = CompatibilityMatrix.run(["--merge", directory, "--output", File.join(directory, "result"), *extra]) }
        [status, output]
      end

      status, output = merge.call("--only", chosen.join(","))
      assert_equal 0, status
      report = JSON.parse(output)
      assert_equal 2, report.fetch("required_cells")
      assert_equal chosen, report.fetch("cells").map { |cell| cell.fetch("id") }

      status, output = merge.call
      assert_equal 1, status
      assert_equal "PARTIAL", JSON.parse(output).fetch("status")

      status, output = merge.call("--only", [ids[1], ids.first].join(","))
      assert_equal 1, status
      assert_equal "UNVERIFIED", JSON.parse(output).fetch("cells").find { |cell| cell.fetch("id") == ids[1] }.fetch("status")

      assert_equal 2, merge.call("--only", "linux/1.0/9.9").first
      assert_equal 2, merge.call("--only", "").first
    end
  end

  def test_failed_identity_probe_cannot_dispatch_the_suite
    Dir.mktmpdir("libtmux-ruby-matrix-") do |directory|
      ruby, tmux = %w[ruby tmux].map { |name| File.join(directory, name) }
      marker = File.join(directory, "dispatched")
      LibTmuxTest::StubExecutable.write(ruby, <<~STUB, MARKER: marker)
        if ARGV.first == "--disable=gems"
          print "4.0.7"
        else
          File.write(MARKER, "")
          exit 7
        end
      STUB
      LibTmuxTest::StubExecutable.write(tmux, <<~STUB)
        puts "tmux 3.7c"
        exit 1
      STUB
      skip "the matrix runs on Linux only" unless RUBY_PLATFORM.include?("linux")
      cell = CompatibilityMatrix.cells.find { |item| item.fetch("id") == "linux/4.0.7/3.7c" }
      result = CompatibilityMatrix.execute(cell, {"4.0.7" => ruby}, {"3.7c" => tmux}, directory)
      assert_equal "WRONG_TOOLCHAIN", result.fetch("status")
      refute File.exist?(marker)
    end
  end

  def test_integration_suite_mode_requires_one_suite_summary
    skip "the matrix runs on Linux only" unless RUBY_PLATFORM.include?("linux")
    cell = CompatibilityMatrix.cells.find { |item| item.fetch("id") == "linux/4.0.7/3.7c" }
    Dir.mktmpdir("libtmux-ruby-matrix-suite-") do |directory|
      ruby, tmux, = fake_toolchain(directory, false, suites: 1)
      result = CompatibilityMatrix.execute(cell, {"4.0.7" => ruby}, {"3.7c" => tmux}, directory, suite: "integration")
      assert_equal "PASS", result.fetch("status")
      assert_equal "integration", result.fetch("suite")
      assert_equal 1, result.fetch("suites").length
      assert CompatibilityMatrix.valid_pass?(result, cell, suite: "integration")
      refute CompatibilityMatrix.valid_pass?(result, cell, suite: "outer")

      report = {"source_digest" => CompatibilityMatrix.digest, "cells" => [result]}
      File.write(File.join(directory, "matrix.json"), JSON.generate(report))
      status = nil
      output, = capture_io do
        status = CompatibilityMatrix.run(["--merge", directory, "--suite", "integration", "--only", cell.fetch("id"),
          "--output", File.join(directory, "merged")])
      end
      assert_equal 0, status, output
      assert_equal "PASS", JSON.parse(output).fetch("status")

      bad_status = nil
      bad_output, = capture_io do
        bad_status = CompatibilityMatrix.run(["--merge", directory, "--suite", "outer", "--only", cell.fetch("id"),
          "--output", File.join(directory, "bad")])
      end
      assert_equal 1, bad_status, bad_output
      assert_equal "INVALID_EVIDENCE", JSON.parse(bad_output).fetch("cells").first.fetch("status")

      unit_status = nil
      unit_output, = capture_io do
        unit_status = CompatibilityMatrix.run(["--merge", directory, "--suite", "integration",
          "--unit-cells", cell.fetch("id"), "--only", cell.fetch("id"), "--output", File.join(directory, "unit_bad")])
      end
      assert_equal 1, unit_status, unit_output
      assert_equal "INVALID_EVIDENCE", JSON.parse(unit_output).fetch("cells").first.fetch("status")
    end
  end

  def test_replay_scratch_directory_does_not_alter_source_digest
    before = CompatibilityMatrix.digest
    Dir.mktmpdir("-libtmux-ruby-replay-", CompatibilityMatrix::ROOT) do |directory|
      File.write(File.join(directory, "fixture.rb"), "puts :probe\n")
      assert_equal before, CompatibilityMatrix.digest
    end
  end

  private

  # Returns paths of a Ruby and a tmux that stand in for a cell's toolchain,
  # the log of the tmux commands, and the log of the sandboxes the Ruby saw.
  def fake_toolchain(directory, leaks, suites: 3)
    ruby, tmux, tmuxes, sandboxes = %w[ruby tmux tmux.log sandboxes].map { |name| File.join(directory, name) }
    File.write(tmuxes, "")
    File.write(ruby, <<~RUBY, perm: 0o755)
      #!#{Gem.ruby}
      if ARGV.first == "--disable=gems"
        print "4.0.7"
        exit
      end
      require "socket"
      File.write("#{sandboxes}", ENV.fetch("TMUX_TMPDIR") + "\n", mode: "a")
      #{'UNIXServer.new(File.join(ENV.fetch("TMUX_TMPDIR"), "custom.sock"))' if leaks}
      #{suites}.times { puts "1 runs, 1 assertions, 0 failures, 0 errors, 0 skips" }
    RUBY
    LibTmuxTest::StubExecutable.write(tmux, <<~'STUB', LOG: tmuxes)
      if ARGV.first == "-V"
        puts "tmux 3.7c"
        exit
      end
      File.write(LOG, "#{ARGV.join(' ')}\n", mode: "a")
      exit 1
    STUB
    [ruby, tmux, tmuxes, sandboxes]
  end
end
