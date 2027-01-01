# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/flaky"
require_relative "../support/stub_executable"
require "libtmux/async"
require "rbconfig"
require "open3"
require "shellwords"
require "socket"

class ProgramTest < Minitest::Test
  def test_program_admission_precedes_launch
    assert_program_admission(LibTmux.method(:start_program))
    Async { assert_program_admission(LibTmux::Async.method(:start_program)) }.wait
  end

  def test_admission_decides_before_a_borrowed_daemon_gains_a_pane
    LibTmux::Server.start(executable: executable) do |server|
      neighbor = server.new_session(name: "neighbor", command: ["/bin/cat"])
      before = server.list_panes.map(&:id)
      server.hooks.set("after-new-session", command: "set-option -gq @program-session yes")
      created = -> { server.run(["show-options", "-gqv", "@program-session"]).text }
      %w[program-argv program-owned].each do |id|
        feature = server.capabilities.feature(id)
        assert_equal ["3.7", supported?], [feature.since, feature.supported?], id
      end
      assert_equal supported?, server.program_support.fetch(:supported)

      if supported?
        server.start_program(["/bin/cat"]) { assert_equal before.length + 1, server.list_panes.length }
        assert_equal "yes\n", created.call
      else
        require_program_support(server.method(:start_program))
        assert_empty created.call
      end
      assert_equal before, server.list_panes.map(&:id)
      assert_equal [neighbor.id], server.list_sessions.map(&:id)
    end
  end

  def test_argv_reaches_the_program_without_a_shell
    Dir.mktmpdir("libtmux-ruby-program-") do |directory|
      # A shell would split this name at the space and end the command at ';'.
      alone = LibTmuxTest::StubExecutable.write(File.join(directory, "one $word;"), 'puts "arguments: #{ARGV.length}"')
      arguments = ["two words", "$HOME", "", "last;"]
      listing = [RbConfig.ruby, "-e", "puts ARGV.map(&:inspect)", *arguments]
      rows = ->(result) { [result.exit_status, result.screen.lines(chomp: true).reject(&:empty?)] }
      check = lambda do |run|
        next unless require_program_support(run)

        assert_equal [0, arguments.map(&:inspect)], rows.call(run.call(listing, executable: executable))
        assert_equal [0, ["arguments: 0"]], rows.call(run.call([alone], executable: executable))
      end
      check.call(LibTmux.method(:run_program))
      Async { check.call(LibTmux::Async.method(:run_program)) }.wait
    end
  end

  def test_the_capability_entry_lists_each_command_a_program_sends
    Dir.mktmpdir("libtmux-ruby-program-") do |directory|
      log = File.join(directory, "clients")
      recorder = LibTmuxTest::StubExecutable.write(File.join(directory, "tmux"), <<~RUBY, TMUX_EXE: executable, LOG: log)
        File.open(LOG, "ab") { |io| io.syswrite(Marshal.dump(ARGV)) }
        exec(TMUX_EXE, *ARGV)
      RUBY
      LibTmux::Server.start(executable: executable) do |daemon|
        server = LibTmux::Server.open(socket_path: daemon.endpoint.socket_path, executable: recorder)
        next unless require_program_support(server.method(:start_program))

        # Each client starts through a Ruby stand-in, which is slow under load.
        allowed = {timeout: 20}
        server.start_program(["/bin/cat"], cwd: directory, environment: {"CHOICE" => "green"}, **allowed) do |program|
          program.send_text("typed")
          program.send_line("line")
          program.send_keys("Enter")
          program.resize(width: 90, height: 30)
          assert_includes program.screen, "line"
          program.send_keys("C-d")
          assert_equal 0, program.wait(**allowed).exit_status
        end
        assert_equal 0, LibTmux.run_program(["/bin/true"], executable: recorder, **allowed).exit_status
        daemon.run(["set-option", "-g", "remain-on-exit", "on"])
        daemon.run(["set-hook", "-g", "after-new-window", "run-shell 'exit 1'"])
        assert_raises(LibTmux::CommandError) { server.start_program(["/bin/true"], **allowed) }

        names = daemon.run(["list-commands", "-F", "\#{command_list_name}"]).text.lines(chomp: true)
        sent = Hash.new { |commands, name| commands[name] = [] }
        File.open(log, "rb") { |io| record_commands(client_command(Marshal.load(io)), names, sent) until io.eof? }
        listed = server.capabilities.feature("program-owned").commands.to_h { |entry| [entry.command, entry.flags.sort] }
        assert_equal listed.sort, sent.transform_values { |flags| flags.uniq.sort }.sort
      ensure
        server&.close
      end
    end
  end

  def test_adapter_is_private_to_the_factories
    assert_raises ArgumentError do
      LibTmux.start_program(["/bin/true"], adapter: nil, executable: executable) { nil }
    end

    Async do
      assert_raises ArgumentError do
        LibTmux::Async.start_program(["/bin/true"], adapter: nil, executable: executable) { nil }
      end
    end.wait
  end

  def test_borrowed_daemon_keeps_its_other_sessions_and_configuration
    LibTmux::Server.start(executable: executable) do |server|
      next unless require_program_support(LibTmux.method(:run_program), server: server)

      neighbor = server.new_session(name: "neighbor", command: ["/bin/cat"])
      original = server.options(scope: :window).get("remain-on-exit").raw
      result = LibTmux.run_program([RbConfig.ruby, "-e", 'puts "final café"; exit 7'], server: server)
      assert_equal 7, result.exit_status
      refute_predicate result, :screen_truncated?
      assert_includes result.screen, "final café"
      assert_equal [neighbor.id], server.list_sessions.map(&:id)
      assert_equal original, server.options(scope: :window).get("remain-on-exit").raw
    end
  end

  def test_borrowed_handoff_retires_the_preparation_pane_before_publication
    LibTmux::Server.start(executable: executable) do |server|
      next unless require_program_support(server.method(:start_program))

      neighbor = server.new_session(name: "neighbor", command: ["/bin/cat"]).list_panes.first
      server.hooks.set("after-kill-pane", command: "set-option -g @killed yes")
      hold_preparation_peer do |held|
        server.start_program(["/bin/cat"]) do |program|
          assert_empty server.run(["show-options", "-gqv", "@killed"]).text
          assert_equal 2, server.list_panes.length, "public handoff left the preparation pane"
          prepare_peer = held.call
          assert prepare_peer.wait_readable(1), "preparation helper still owns the peer"
          assert_nil prepare_peer.read_nonblock(1, exception: false)
          assert_nil program.close
          assert_equal [neighbor.id], server.list_panes.map(&:id)
        end
      end
    end
  end

  def test_borrowed_cancellation_retires_admitted_preparation
    LibTmux::Server.start(executable: executable) do |server|
      next unless require_program_support(server.method(:start_program))

      neighbor = server.new_session(name: "neighbor", command: ["/bin/cat"])
      token = LibTmux::Cancellation.new
      native = server.method(:create_window)
      server.define_singleton_method(:create_window) do |reference, **options|
        token.cancel
        native.call(reference, **options)
      end
      hold_preparation_peer do |held|
        failure = assert_raises(LibTmux::Cancelled) { server.start_program(["/bin/true"], cancel: token) }
        assert_equal :not_sent, failure.delivery
        assert_empty failure.cleanup_errors
        assert_equal [neighbor.id], server.list_sessions.map(&:id)
        prepare_peer = held.call
        assert prepare_peer.wait_readable(1), "cancelled launch left the preparation peer open"
        assert_nil prepare_peer.read_nonblock(1, exception: false)
      end
    ensure
      token&.close
    end
  end

  def test_a_program_does_not_depend_on_the_users_history_and_title_options
    LibTmux::Server.start(executable: executable) do |server|
      next unless require_program_support(LibTmux.method(:run_program), server: server)

      server.options(scope: :session).set("history-limit", 0)
      server.run(["set-option", "-gw", "allow-set-title", "off"])
      neighbor = server.new_session(name: "neighbor", command: ["/bin/cat"])
      app = 'puts "retained café"; 55.times { puts "next line" }; exit 7'
      result = LibTmux.run_program([RbConfig.ruby, "-e", app], server: server, height: 8)
      assert_equal 7, result.exit_status
      assert_includes result.screen, "retained café"
      refute_predicate result, :screen_truncated?
      assert_equal "0", neighbor.display("\#{history_limit}").text.chomp
      assert_equal "0", server.options(scope: :session).get("history-limit").raw
    end
  end

  def test_custom_retention_captures_only_the_requested_history
    argv = [RbConfig.ruby, "-e", 'puts "first marker"; 40.times { puts "row" }; puts "last marker"']
    assert_raises(ArgumentError) { LibTmux.start_program(argv, executable: executable, history_lines: 101) }
    return unless require_program_support(LibTmux.method(:run_program))

    result = LibTmux.run_program(argv, executable: executable, height: 4, history_lines: 0)
    refute_includes result.screen, "first marker"
    assert_includes result.screen, "last marker"
  end

  def test_a_result_reports_rows_that_left_the_history
    return unless require_program_support(LibTmux.method(:run_program))

    app = [RbConfig.ruby, "-e", "puts (1..Integer(ARGV[0])).to_a"]
    captured = {}
    check = lambda do |adapter, run|
      [33, 34, 500].each do |count|
        result = run.call([*app, count.to_s], executable: executable, history_lines: 10, timeout: 20)
        rows = result.screen.lines(chomp: true).reject(&:empty?)
        captured["#{adapter}, #{count}"] = [rows.first, rows.last, rows.length, result.screen_truncated?]
      end
    end
    check.call("core", LibTmux.method(:run_program))
    Async { check.call("Async", LibTmux::Async.method(:run_program)) }.wait
    # 24 visible rows, of which the cursor holds the last, and 10 above them.
    expected = {33 => ["1", "33", 33, false], 34 => ["2", "34", 33, true], 500 => ["468", "500", 33, true]}
    assert_equal %w[core Async].product(expected.keys).to_h { |adapter, count| ["#{adapter}, #{count}", expected[count]] }, captured
  end

  def test_a_pane_that_grows_still_fills_its_history
    return unless require_program_support

    # One row is visible at first. Then 100 rows come back from the history.
    kept = {}
    check = lambda do |adapter, mod|
      [[100, 400], [0, 250], [100, 203]].each do |history, count|
        script = "i=1; while [ $i -le #{count} ]; do echo row$i; i=$((i+1)); done; read line; exit 7"
        mod.start_program(["/bin/sh", "-c", script], executable: executable, height: 1, history_lines: history, timeout: 20) do |program|
          wait_until("the program did not print") { program.screen.include?("row#{count}\n") || program.screen.start_with?("\n") }
          program.resize(width: 80, height: 100)
          program.send_line("")
          result = program.wait(timeout: 20)
          kept["#{adapter}, history #{history}, #{count} rows"] = [rows(result.screen).grep(/\Arow/).length, result.screen_truncated?]
        end
      end
    end
    check.call("core", LibTmux)
    Async { check.call("Async", LibTmux::Async) }.wait
    # The cursor's row and the line that was typed take two of the rows.
    expected = {"history 100, 400 rows" => [198, true], "history 0, 250 rows" => [98, true], "history 100, 203 rows" => [198, true]}
    assert_equal %w[core Async].product(expected.to_a).to_h { |adapter, (label, outcome)| ["#{adapter}, #{label}", outcome] }, kept
  end

  # tmux gives each expansion 100 ms and leaves the rest of it empty.
  def test_a_reply_that_tmux_cut_short_is_read_again
    return unless require_program_support

    sizes = '#{history_size} #{pane_width} #{pane_height}'
    cuts = {
      "sizes" => [sizes, ""], "last size" => [sizes, sizes.delete_suffix('#{pane_height}')],
      "start row" => [/(?<=-S'\\'' '\\'')-10/, "0"], "geometry" => ['#{&&:#{e|<=:#{pane_width},256},#{e|<=:#{pane_height},100}}', ""],
      "guard" => [/\A\#\{&&:\#\{==:\#\{pane_pid\}.*/m, ""], "target" => [/\A\#\{\?\#\{&&:.*/m, ""]
    }
    outcomes = {}
    with_cut_replies do |tmux, cut|
      check = lambda do |adapter, start|
        LibTmux::Server.start(executable: executable, timeout: 20) do |daemon|
          server = LibTmux::Server.open(socket_path: daemon.endpoint.socket_path, executable: tmux)
          daemon.new_session(command: ["/bin/cat"])
          app = ["/bin/sh", "-c", "i=1; while [ $i -le 500 ]; do echo row$i; i=$((i+1)); done; cat"]
          start.call(app, server: server, history_lines: 10, timeout: 20) do |program|
            wait_until("the program did not print") { program.screen(timeout: 20).include?("row500") }
            expected = program.capture_screen(timeout: 20)
            cuts.each do |label, (part, rest)|
              # A target is only read after a guard that refused.
              cut.call([*([cuts.fetch("guard")] if label == "target"), [part, rest]])
              seen = program.capture_screen(timeout: 20)
              outcomes["#{adapter}, #{label}"] = [cut.call(nil), seen.text == expected.text, seen.truncated?]
            end
          end
          daemon.run(["set-option", "-g", "remain-on-exit", "on"])
          daemon.run(["set-hook", "-g", "after-new-window", "run-shell 'exit 1'"])
          cut.call([[/(?<=\}) \#\{pane_id\}\z/, ""]])
          error = assert_raises(LibTmux::CommandError) { start.call(["/bin/true"], server: server, timeout: 20) }
          outcomes["#{adapter}, failed start"] = [cut.call(nil), error.cleanup_errors.empty?, daemon.list_panes.one?]
        ensure
          server&.close
        end
      end
      check.call("core", ->(argv, **options, &block) { LibTmux.start_program(argv, **options, &block) })
      Async { check.call("Async", ->(argv, **options, &block) { LibTmux::Async.start_program(argv, **options, &block) }) }.wait
    end
    assert_equal %w[core Async].product([*cuts.keys, "failed start"]).to_h { |pair| [pair.join(", "), [0, true, true]] }, outcomes
  end

  def test_a_hooks_text_does_not_hide_the_byte_limit
    return unless require_program_support

    # 190 rows of 400 bytes fit the screen and its history, but not 64 KiB.
    argv = [RbConfig.ruby, "-e", 'puts ["é" * 200] * 190; exit 7']
    seen = {}
    check = lambda do |adapter, mod|
      LibTmux::Server.start(executable: executable, timeout: 20) do |server|
        server.new_session(command: ["/bin/cat"])
        server.run(["set-hook", "-g", "after-display-message", "run-shell \"printf '%06000d\\n' 0\""])
        result = mod.run_program(argv, server: server, width: 210, height: 100, timeout: 20)
        seen[adapter] = [result.exit_status, result.screen.bytesize <= 65_536, result.screen_truncated?]
      end
    end
    check.call("core", LibTmux)
    Async { check.call("Async", LibTmux::Async) }.wait
    assert_equal({"core" => [7, true, true], "Async" => [7, true, true]}, seen)
  end

  def test_cancellation_after_creation_removes_a_pane_that_would_be_retained
    LibTmux::Server.start(executable: executable) do |server|
      next unless require_program_support(server.method(:start_program))

      neighbor = server.new_session(name: "neighbor", command: ["/bin/cat"])
      server.options(scope: :window).set("remain-on-exit", true)
      token = LibTmux::Cancellation.new
      native = server.method(:new_session)
      server.define_singleton_method(:new_session) do |**args|
        native.call(**args).tap { token.cancel }
      end
      assert_raises(LibTmux::Cancelled) { server.start_program(["/bin/true"], cancel: token) }
      assert_equal [neighbor.id], server.list_sessions.map(&:id)
      assert_equal "on", server.options(scope: :window).get("remain-on-exit").raw
    ensure
      token&.close
    end
  end

  def test_a_respawned_pane_cannot_receive_input_or_be_destroyed_by_the_old_owner
    LibTmux::Server.start(executable: executable) do |server|
      next unless require_program_support(LibTmux.method(:start_program), server: server)

      program = LibTmux.start_program(["/bin/cat"], server: server)
      pane = server.list_panes.fetch(0)
      pane.respawn(command: ["/bin/cat"], kill: true)
      assert_raises(LibTmux::TargetNotFoundError) { program.send_text("belongs to the old program") }
      assert_raises(LibTmux::TargetNotFoundError) { program.wait }
      program.close
      assert_equal [pane.id], server.list_panes.map(&:id)
      refute_includes pane.capture.text, "belongs to the old program"
    ensure
      program&.close
    end
  end

  def test_an_active_program_loses_its_daemon_without_touching_a_replacement
    LibTmux::Server.start(executable: executable) do |replacement|
      next unless require_program_support(replacement.method(:start_program))

      witness = replacement.new_session(name: "witness", command: ["/bin/cat"]).list_panes.first
      socket = daemon_pid = source = program = nil
      LibTmux::Server.start(executable: executable) do |original|
        socket = original.endpoint.socket_path
        daemon_pid = original.program_support.fetch(:pid)
        source = LibTmux::Server.open(socket_path: socket, executable: executable)
        program = source.start_program(["/bin/cat"])
      end
      assert_raises(Errno::ECHILD) { Process.waitpid(daemon_pid, Process::WNOHANG) }
      recreated = Dir.mkdir(File.dirname(socket), 0o700)
      File.link(replacement.endpoint.socket_path, socket)

      failure = assert_raises(LibTmux::TargetNotFoundError) { program.wait }
      assert_equal :not_sent, failure.delivery
      assert_raises(LibTmux::TargetNotFoundError) { program.send_text("do not dispatch") }
      assert_nil program.close
      assert_nil program.close
      assert File.identical?(replacement.endpoint.socket_path, socket)
      assert_equal [witness.id], replacement.list_panes.map(&:id)
      refute_includes witness.capture.text, "do not dispatch"
    ensure
      begin
        program&.close
      ensure
        source&.close
        if recreated
          File.unlink(socket) if File.socket?(socket)
          Dir.rmdir(File.dirname(socket))
        end
      end
    end
  end

  def test_daemon_disconnect_leaves_in_flight_input_uncertain
    LibTmux::Server.start(executable: executable) do |source|
      next unless require_program_support(source.method(:start_program))

      source.new_session(name: "witness", command: ["/bin/cat"])
      daemon_pid = source.program_support.fetch(:pid)
      source.start_program(["/bin/cat"]) do |program|
        source.hooks.set("after-send-keys", command: "wait-for -S program-dispatched ; wait-for program-client-held")
        request = Thread.new do
          program.send_text("input before daemon exit")
        rescue LibTmux::Error => error
          error
        end
        source.wait_for("program-dispatched")
        assert request.alive?, "native client completed while the hook was held"
        Process.kill("KILL", daemon_pid)
        assert request.join(2), "client did not observe daemon disconnect"
        failure = request.value
        assert_instance_of LibTmux::TargetNotFoundError, failure
        assert_equal :possibly_sent, failure.delivery
        assert_equal :command, failure.phase
        assert_nil program.close
      ensure
        request&.join
      end
    end
  end

  def test_a_close_that_loses_the_daemon_has_nothing_left_to_remove
    return unless require_program_support

    closed = {}
    check = lambda do |adapter, mod|
      LibTmux::Server.start(executable: executable, timeout: 20) do |source|
        source.new_session(name: "witness", command: ["/bin/cat"])
        daemon_pid = source.program_support.fetch(:pid)
        program = mod.start_program(["/bin/cat"], server: source, timeout: 20)
        # The daemon accepts no client, so the close cannot finish before it ends.
        Process.kill("STOP", daemon_pid)
        ending = Thread.new do
          sleep 0.3
          Process.kill("KILL", daemon_pid)
        end
        closed[adapter] = program.close.inspect
      rescue LibTmux::Error => error
        closed[adapter] = "#{error.class}, #{error.delivery}"
      ensure
        ending&.join
      end
    end
    check.call("core", LibTmux)
    Async { check.call("Async", LibTmux::Async) }.wait
    assert_equal({"core" => "nil", "Async" => "nil"}, closed)
  end

  def test_a_supervisor_ends_with_its_terminal
    LibTmux::Server.start(executable: executable, timeout: 20) do |source|
      next unless require_program_support(source.method(:start_program))

      source.new_session(name: "witness", command: ["/bin/cat"], timeout: 20)
      daemon_pid = source.program_support(timeout: 20).fetch(:pid)
      source.start_program(["/bin/cat"], timeout: 20) do |program|
        supervisor = program.instance_variable_get(:@pid)
        Process.kill("KILL", daemon_pid)
        # The handle is still open, so only the lost terminal can end it.
        wait_until("the supervisor outlived its terminal") { !running?(supervisor) }
      end
    end
  end

  def test_same_start_command_respawn_cannot_reuse_a_completed_generation
    LibTmux::Server.start(executable: executable) do |server|
      next unless require_program_support(server.method(:start_program))

      program = server.start_program(["/bin/cat"])
      pane = server.list_panes.fetch(0)
      pane.options.set("remain-on-exit", true)
      server.run(["respawn-pane", "-k", "-t", pane.id])
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
      until pane.display("\#{pane_dead}").text.chomp == "1"
        flunk "replacement did not exit" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        sleep 0.01
      end
      assert_raises(LibTmux::TargetNotFoundError) { program.screen }
      program.close
      assert_equal [pane.id], server.list_panes.map(&:id)
    ensure
      program&.close
    end
  end

  def test_resize_refuses_when_the_pane_leaves_its_owned_window
    LibTmux::Server.start(executable: executable) do |server|
      next unless require_program_support(server.method(:start_program))

      neighbor = server.new_session(name: "neighbor", command: ["/bin/cat"]).list_panes.first
      server.start_program(["/bin/cat"]) do |program|
        pane = server.list_panes.find { |candidate| candidate.id != neighbor.id }
        original_window = pane.display('#{window_id}').text
        assert server.run(["split-window", "-d", "-t", pane.id, "/bin/cat"]).success?
        sizes = -> { server.run(["list-windows", "-a", "-F", '#{window_id}:#{window_width}x#{window_height}']).text }
        pane.move(neighbor.ref, direction: :vertical)
        assert_equal neighbor.display('#{window_id}').text, pane.display('#{window_id}').text
        refute_equal original_window, pane.display('#{window_id}').text
        before = sizes.call

        assert_raises(LibTmux::TargetNotFoundError) { program.resize(width: 99, height: 31) }
        assert_raises(ArgumentError) { program.resize(width: 99, height: 31, window: nil) }
        assert_equal before, sizes.call
      end
    end
  end

  def test_screen_and_wait_preserve_completion_across_external_geometry_refusal
    LibTmux::Server.start(executable: executable) do |server|
      next unless require_program_support(server.method(:start_program))

      neighbor = server.new_session(name: "wide", command: ["/bin/cat"], width: 1025, height: 300).list_panes.first
      script = 'STDIN.readline; puts "final marker"; exit 7'
      server.start_program([RbConfig.ruby, "-e", script]) do |program|
        pane = server.list_panes.find { |candidate| candidate.id != neighbor.id }
        pane.move(neighbor.ref, direction: :horizontal)
        width, height = pane.display('#{pane_width} #{pane_height}').text.split.map(&:to_i)
        assert_operator width, :>, 256
        assert_operator height, :>, 100
        server.hooks.set("after-capture-pane", command: "set-option -gq @program-capture-ran yes")

        failure = assert_raises(LibTmux::CapacityError) { program.capture_screen }
        assert_instance_of LibTmux::Program::ScreenGeometryError, failure
        assert_equal :admission, failure.phase
        assert_equal :not_sent, failure.delivery
        assert_match(/256 columns.*100 rows/, failure.message)
        program.send_keys("Enter")
        assert_raises(LibTmux::CapacityError) { program.wait }
        assert_empty server.run(["show-options", "-gqv", "@program-capture-ran"]).text

        destination = pane.display('#{window_id}').text.strip
        assert server.run(["resize-window", "-t", destination, "-x", "192", "-y", "99"]).success?
        result = program.wait
        assert_equal 7, result.exit_status
        assert_includes result.screen, "final marker"
        assert_equal "yes\n", server.run(["show-options", "-gqv", "@program-capture-ran"]).text
      end
      assert_equal [neighbor.id], server.list_panes.map(&:id)
    end
  end

  def test_an_exit_is_returned_when_the_final_title_is_not_shown
    return unless require_program_support

    final = ->(pane) { pane.display("\#{pane_title}").text.start_with?("LIBTMUX-FINISHED") }
    # A script, what another client does, the exit, and whether the title shows.
    cases = {
      "unfinished DCS" => ["printf 'done\\033Pq#0'; exit 7", ->(*) {}, [7, nil], true],
      "background supervisor" => ["stty tostop; set -m; (sleep 0.3; kill -KILL $$) & echo done; sleep 5", ->(*) {}, [nil, 9], true],
      "other title" => ["echo done; exit 7", lambda do |server, pane|
        wait_until("the program did not end") { final.call(pane) }
        server.run(["select-pane", "-t", pane.id, "-T", "other"])
      end, [7, nil], false],
      "suspended output" => ["echo done; read line; exit 7", lambda do |server, pane|
        wait_until("the program did not start") { pane.capture.text.include?("done") }
        server.run(["send-keys", "-t", pane.id, "C-s", "Enter"])
      end, [7, nil], false]
    }
    outcomes = {}
    check = lambda do |adapter, start|
      LibTmux::Server.start(executable: executable, timeout: 20) do |server|
        neighbor = server.new_session(command: ["/bin/cat"]).list_panes.first
        cases.each do |label, (script, interfere)|
          program = start.call(["/bin/sh", "-c", script], server: server, timeout: 20)
          pane = server.list_panes.find { |candidate| candidate.id != neighbor.id }
          interfere.call(server, pane)
          result = program.wait(timeout: 10)
          outcomes["#{adapter}, #{label}"] = [result.screen.lines(chomp: true).first, [result.exit_status, result.signal],
            result.screen_truncated?, final.call(pane)]
          assert_same result, program.wait
          # The supervisor also notices an owner that is gone.
          program.instance_variable_get(:@peer).close
          wait_until("#{label}: the pane outlived its owner") { server.list_panes.map(&:id) == [neighbor.id] }
        rescue LibTmux::Error => error
          outcomes["#{adapter}, #{label}"] = "#{error.class}: #{error.message}"
        ensure
          program&.close
        end
      end
    end
    check.call("core", ->(argv, **options) { LibTmux.start_program(argv, **options) })
    Async { check.call("Async", ->(argv, **options) { LibTmux::Async.start_program(argv, **options) }) }.wait
    expected = %w[core Async].product(cases.to_a).to_h { |adapter, (label, (*, exit, shown))| ["#{adapter}, #{label}", ["done", exit, !shown, shown]] }
    assert_equal expected, outcomes
  end

  def test_an_exit_is_returned_beside_a_child_that_writes_without_a_pause
    return unless require_program_support

    # The terminal always has unread output, which the final title has to pass.
    script = "yes bg & child=$!; (sleep 8; kill -KILL $child) & sleep 0.3; exit 7"
    outcomes = {"core" => [], "Async" => []}
    check = lambda do |adapter, mod|
      2.times do
        mod.start_program(["/bin/sh", "-c", script], executable: executable, timeout: 20) do |program|
          result = program.wait(timeout: 5)
          outcomes[adapter] << [result.exit_status, result.screen.start_with?("bg\nbg\n"), result.screen_truncated?]
        rescue LibTmux::Error => error
          outcomes[adapter] << error.class
        end
      end
    end
    check.call("core", LibTmux)
    Async { check.call("Async", LibTmux::Async) }.wait
    assert_equal({"core" => [[7, true, true]] * 2, "Async" => [[7, true, true]] * 2}, outcomes)
  end

  def test_an_exit_is_returned_when_the_deadline_is_near
    return unless require_program_support

    children = {
      "sets titles" => "(trap '' HUP; while :; do printf '\\033]2;x\\007'; sleep 0.005; done) & child=$!",
      "writes" => "yes bg & child=$!"
    }
    # The application ends at a given time of the system's monotonic clock.
    ending = "(sleep 9; kill -KILL $child) & \"$1\" --disable=gems -e 'sleep [Float(ARGV[0]) - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max' \"$2\"; exit 7"
    clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    outcomes = {}
    check = lambda do |adapter, mod|
      LibTmux::Server.start(executable: executable, timeout: 20) do |server|
        children.each do |label, child|
          argv = ->(finish) { ["/bin/sh", "-c", "#{child}; #{ending}", "sh", RbConfig.ruby, finish.to_s] }
          attempt = lambda do |call, &block|
            # A busy machine can use up the time of one attempt by itself.
            5.times do
              break if (outcomes["#{adapter}, #{label}, #{call}"] = block.call.exit_status) == 7
            rescue LibTmux::Error => error
              outcomes["#{adapter}, #{label}, #{call}"] = error.class
            end
          end
          [1.0, 0.5].each do |limit|
            attempt.call("wait(timeout: #{limit})") do
              mod.start_program(argv.call(0), server: server, timeout: 20) do |program|
                assert program.instance_variable_get(:@peer).wait_readable(20), "the program did not end"
                program.wait(timeout: limit)
              end
            end
          end
          attempt.call("run_program") { mod.run_program(argv.call(clock.call + 4.1), server: server, timeout: 5) }
        end
      end
    end
    check.call("core", LibTmux)
    Async { check.call("Async", LibTmux::Async) }.wait
    calls = ["wait(timeout: 1.0)", "wait(timeout: 0.5)", "run_program"]
    assert_equal %w[core Async].product(children.keys, calls).to_h { |words| [words.join(", "), 7] }, outcomes
  end

  def test_a_program_can_signal_its_own_process_group
    return unless require_program_support

    # Every signal that a program can ignore and Ruby can catch.
    names = Signal.list.keys & %w[ABRT ALRM CONT HUP INT IO PIPE PROF QUIT SYS TERM TRAP TSTP TTIN TTOU URG USR1 USR2 VTALRM WINCH XCPU XFSZ]
    script = "for name in #{names.join(" ")}; do trap '' $name; kill -$name 0; done; echo done; exit 7"
    outcomes = {}
    check = lambda do |adapter, mod|
      result = mod.run_program(["/bin/sh", "-c", script], executable: executable, timeout: 20)
      outcomes["#{adapter}, ignored"] = [result.exit_status, result.screen.lines(chomp: true).first]
      result = mod.run_program(["/bin/sh", "-c", "kill -TERM 0; sleep 5"], executable: executable, timeout: 20)
      outcomes["#{adapter}, TERM"] = result.signal
      # Nothing survives this one, and a borrowed daemon outlives the pane.
      LibTmux::Server.start(executable: executable, timeout: 20) do |server|
        server.new_session(command: ["/bin/cat"])
        [{executable: executable}, {server: server}].each do |place|
          error = assert_raises(LibTmux::OutcomeUnknown) { mod.run_program(["/bin/sh", "-c", "kill -KILL 0"], timeout: 20, **place) }
          outcomes["#{adapter}, KILL, #{place.keys.first}"] = error.message
        end
      end
    end
    check.call("core", LibTmux)
    Async { check.call("Async", LibTmux::Async) }.wait
    killed = "program supervisor ended before it reported the exit"
    expected = {"ignored" => [7, "done"], "TERM" => 15, "KILL, executable" => killed, "KILL, server" => killed}
    assert_equal %w[core Async].product(expected.to_a).to_h { |adapter, (label, outcome)| ["#{adapter}, #{label}", outcome] }, outcomes
  end

  def test_a_program_that_stops_itself_goes_on_as_in_a_plain_pane
    return unless require_program_support

    own_group = "Process.setpgid(0, 0); Signal.trap('TTIN', 'SYSTEM_DEFAULT'); exec('/bin/sh', '-c', ARGV[0])"
    cases = {
      "STOP" => ["/bin/sh", "-c", "kill -STOP $$; exit 7"],
      "STOP, with a child" => ["/bin/sh", "-c", "sleep 0.2 & kill -STOP 0; wait; exit 7"],
      "STOP, own group" => [RbConfig.ruby, "-e", own_group, "kill -STOP $$; exit 7"],
      "STOP, own group with a child" => [RbConfig.ruby, "-e", own_group, "sleep 1 & sleep 0.5; kill -STOP 0; wait; exit 7"],
      "TTIN, own group" => [RbConfig.ruby, "-e", own_group, "sleep 0.5; kill -TTIN $$; exit 7"]
    }
    outcomes = {}
    check = lambda do |adapter, mod|
      cases.each do |label, argv|
        mod.start_program(argv, executable: executable, timeout: 20) do |program|
          outcomes["#{adapter}, #{label}"] = program.wait(timeout: 10).exit_status
        rescue LibTmux::DeadlineExceeded => error
          outcomes["#{adapter}, #{label}"] = error.class
        end
      end
    end
    check.call("core", LibTmux)
    Async { check.call("Async", LibTmux::Async) }.wait
    assert_equal %w[core Async].product(cases.keys).to_h { |pair| [pair.join(", "), 7] }, outcomes
  end

  def test_a_program_that_leaves_its_process_group_can_read_the_terminal
    return unless require_program_support

    # Like timeout(1), this leads its child out of the foreground. The read has
    # stopped the child before the program itself is in that group.
    wrapper = <<~'RUBY'
      %w[TTIN TTOU].each { |name| Signal.trap(name, "SYSTEM_DEFAULT") }
      child = Process.spawn("/bin/sh", "-c", "read answer; echo \"got $answer\"; exit 3", pgroup: true)
      _, status = Process.wait2(child, Process::WUNTRACED)
      puts(status.stopped? ? "ready" : "the child did not stop")
      $stdout.flush
      Process.setpgid(0, child)
      _, status = Process.wait2(child)
      exit status.exitstatus
    RUBY
    # A shell with job control gives the foreground to each of its jobs.
    job = %q(/bin/sh -c 'echo rea""dy; read answer; echo "got $answer"'; exit 3)
    cases = {"wrapper" => [[RbConfig.ruby, "-e", wrapper], nil], "job control" => [["/bin/sh", "-i"], job]}
    outcomes = {}
    check = lambda do |adapter, mod|
      cases.each do |label, (argv, command)|
        mod.start_program(argv, executable: executable, timeout: 20, width: 200) do |program|
          program.send_line(command, timeout: 20) if command
          wait_until("#{label}: the program did not start") { rows(program.screen(timeout: 20)).any? { |row| row.end_with?("ready") } }
          program.send_line("yes", timeout: 20)
          result = program.wait(timeout: 20)
          outcomes["#{adapter}, #{label}"] = [result.exit_status, rows(result.screen).include?("got yes")]
        rescue LibTmux::Error => error
          outcomes["#{adapter}, #{label}"] = error.class
        end
      end
    end
    check.call("core", LibTmux)
    Async { check.call("Async", LibTmux::Async) }.wait
    assert_equal %w[core Async].product(cases.keys).to_h { |pair| [pair.join(", "), [3, true]] }, outcomes
  end

  def test_a_program_starts_with_the_signals_of_a_plain_pane
    return unless require_program_support

    Dir.mktmpdir("libtmux-ruby-program-") do |directory|
      # tmux leaves ALRM and USR2 as its own parent set them, or resets them.
      deaf = LibTmuxTest::StubExecutable.write(File.join(directory, "tmux"), <<~RUBY, TMUX_EXE: executable)
        %w[ALRM USR2].each { |name| Signal.trap(name, "IGNORE") }
        exec(TMUX_EXE, *ARGV)
      RUBY
      # Ruby tells an ignored signal from one with its default action.
      app = <<~'RUBY'
        names = Signal.list.keys - %w[EXIT KILL STOP SEGV BUS ILL FPE VTALRM]
        ignored = names.select { |name| Signal.trap(name, "SYSTEM_DEFAULT") == "IGNORE" rescue false }
        File.write("#{ARGV[0]}.part", "ignored: #{ignored.sort.join(" ")}")
        File.rename("#{ARGV[0]}.part", ARGV[0])
      RUBY
      argv = ->(path) { [RbConfig.ruby, "--disable=gems,rubyopt", "-e", app, path] }
      LibTmux::Server.start(executable: deaf, timeout: 20) do |server|
        plain, program = %w[plain program].map { |name| File.join(directory, name) }
        server.new_session(command: argv.call(plain))
        wait_until("the plain pane did not start") { File.exist?(plain) }
        server.new_session(command: ["/bin/cat"])
        LibTmux.run_program(argv.call(program), server: server, timeout: 20)
        assert_includes File.read(plain), "ALRM"
        assert_equal File.read(plain), File.read(program)
      end
    end
  end

  def test_closing_retires_a_descendant_that_ignores_hangup
    return unless require_program_support

    Dir.mktmpdir("libtmux-ruby-program-") do |directory|
      ready = File.join(directory, "ready")
      escaped = File.join(directory, "escaped")
      source = <<~RUBY
        fork do
          Signal.trap("HUP", "IGNORE")
          Signal.trap("TERM", "IGNORE")
          File.write(ARGV[0], "ready")
          sleep 0.8
          File.write(ARGV[1], "survived close")
        end
        sleep 2
      RUBY
      LibTmux.start_program([RbConfig.ruby, "-e", source, ready, escaped], executable: executable) do
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
        until File.exist?(ready)
          flunk "descendant did not start" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          sleep 0.01
        end
      end
      sleep 0.9
      refute_path_exists escaped
    end
  end

  def test_a_printing_hook_does_not_hide_a_replaced_pane
    outcomes = {}
    check = lambda do |adapter, start|
      LibTmux::Server.start(executable: executable) do |server|
        program = start.call(["/bin/cat"], server: server, timeout: 20)
        server.run(["set-hook", "-g", "after-display-message", "display-message -p noise"])
        server.list_panes.fetch(0).respawn(command: ["/bin/cat"], kill: true)
        {screen: -> { program.screen }, send_text: -> { program.send_text("theirs") }, wait: -> { program.wait }}.each do |name, call|
          call.call
          outcomes["#{adapter}, #{name}"] = "returned"
        rescue LibTmux::Error => error
          outcomes["#{adapter}, #{name}"] = error.class.name
        end
      ensure
        program&.close
      end
    end
    return unless require_program_support

    check.call("core", LibTmux.method(:start_program))
    Async { check.call("Async", LibTmux::Async.method(:start_program)) }.wait
    labels = %w[core Async].product(%w[screen send_text wait]).map { |pair| pair.join(", ") }
    assert_equal labels.to_h { |label| [label, "LibTmux::TargetNotFoundError"] }, outcomes
  end

  def test_a_wait_in_flight_reports_a_lost_pane
    outcomes = {}
    check = lambda do |adapter, start, event, (command, *arguments)|
      LibTmux::Server.start(executable: executable) do |server|
        server.new_session(command: ["/bin/cat"])
        program = start.call(["/bin/cat"], server: server, timeout: 20)
        pane = server.list_panes.map(&:id).last
        server.run(["set-option", "-p", "-t", pane, "remain-on-exit", "on"])
        # This hook holds tmux's command queue while the replacement ends.
        server.run(["set-hook", "-g", "window-renamed", "run-shell 'sleep 0.5'"])
        # The pane goes after the wait has checked it and before it reads the exit.
        program.define_singleton_method(:read_status) do
          server.run(["rename-window", "-t", pane, "theirs"])
          server.run([command, "-t", pane, *arguments])
          @peer.wait_readable(5)
          super()
        end
        failure = assert_raises(LibTmux::Error) { program.wait(timeout: 10) }
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
        panes = -> { server.run(["list-panes", "-a", "-F", "\#{pane_id} \#{pane_dead_status}"]).text.lines(chomp: true).grep(/\A#{pane} /) }
        sleep 0.02 until command == "kill-pane" || panes.call == ["#{pane} 42"] || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        program.close
        outcomes["#{adapter}, #{event}"] = [failure.class, panes.call.size]
      ensure
        program&.close
      end
    end
    return unless require_program_support

    events = {"replaced" => ["respawn-pane", "-k", "echo theirs; exit 42"], "removed" => ["kill-pane"]}
    events.each { |event, argv| check.call("core", LibTmux.method(:start_program), event, argv) }
    Async { events.each { |event, argv| check.call("Async", LibTmux::Async.method(:start_program), event, argv) } }.wait
    expected = {"replaced" => [LibTmux::TargetNotFoundError, 1], "removed" => [LibTmux::TargetNotFoundError, 0]}
    assert_equal %w[core Async].product(expected.to_a).to_h { |adapter, (event, outcome)| ["#{adapter}, #{event}", outcome] }, outcomes
  end

  def test_a_users_hook_that_prints_or_fails_leaves_nothing_behind
    failing = {"after-new-session" => "new-session", "after-new-window" => "new-window", "after-show-environment" => nil}
    printing = [*failing.keys, "after-set-option", "after-display-message", "after-kill-pane"]
    outcomes = {}
    check = lambda do |adapter, run|
      LibTmux::Server.start(executable: executable) do |server|
        neighbor = server.new_session(name: "neighbor", command: ["/bin/cat"])
        attempt = lambda do |label|
          result = run.call(["/bin/sh", "-c", "echo hello; exit 5"], server: server, timeout: 20)
          outcomes["#{adapter}, #{label}"] = [result.exit_status, result.screen.lines(chomp: true).reject(&:empty?), result.screen_truncated?]
        rescue LibTmux::Error => error
          outcomes["#{adapter}, #{label}"] = "#{error.class}: #{error.message}"
        ensure
          assert_equal [neighbor.id], server.list_sessions.map(&:id), "#{adapter}, #{label}: the start left a session"
        end
        printing.each { |hook| server.run(["set-hook", "-g", hook, "run-shell 'echo noise'"]) }
        attempt.call("print")
        printing.each { |hook| server.run(["set-hook", "-gu", hook]) }
        failing.each_key do |hook|
          server.run(["set-hook", "-g", hook, "run-shell 'exit 1'"])
          attempt.call(hook)
          server.run(["set-hook", "-gu", hook])
        end
      end
    end
    return unless require_program_support

    check.call("core", LibTmux.method(:run_program))
    Async { check.call("Async", LibTmux::Async.method(:run_program)) }.wait
    expected = {"print" => [5, ["hello"], false], "after-show-environment" => [5, ["hello"], false]}
    failing.compact.each { |hook, command| expected[hook] = "LibTmux::CommandError: tmux #{command} failed and gave no reason, which a failing hook can cause" }
    assert_equal %w[core Async].product(expected.to_a).to_h { |adapter, (label, outcome)| ["#{adapter}, #{label}", outcome] }, outcomes
  end

  def test_a_failed_start_removes_its_pane_and_leaves_the_users
    return unless require_program_support

    hooks = ["new-session", "new-window"].product(["split-window -h 'sleep 60'", "link-window -s neighbor:logs"])
    left = {}
    check = lambda do |adapter, run|
      LibTmux::Server.start(executable: executable, timeout: 20) do |server|
        server.new_session(name: "neighbor", command: ["/bin/cat"]).new_window(name: "logs", command: ["/bin/cat"])
        # tmux keeps the pane of each process that the cleanup only ends.
        server.run(["set-option", "-g", "remain-on-exit", "on"])
        hooks.each do |command, effect|
          server.run(["set-hook", "-g", "after-#{command}", "#{effect} ; run-shell 'exit 1'"])
          error = assert_raises(LibTmux::CommandError) { run.call(["/bin/true"], server: server, timeout: 20) }
          assert_match(/\Atmux #{command} failed/, error.message)
          server.run(["set-hook", "-gu", "after-#{command}"])
          commands = server.run(["list-panes", "-a", "-F", "\#{pane_start_command}"]).text.lines(chomp: true)
          left["#{adapter}, #{command}, #{effect}"] = [error.cleanup_errors, commands.grep(/program_child/).length, commands.grep(/sleep 60/).length]
          server.run(["kill-session", "-a", "-t", "=neighbor"])
        end
      end
    end
    check.call("core", LibTmux.method(:run_program))
    Async { check.call("Async", LibTmux::Async.method(:run_program)) }.wait
    expected = %w[core Async].product(hooks).to_h do |adapter, (command, effect)|
      ["#{adapter}, #{command}, #{effect}", [[], 0, effect.start_with?("split-window") ? 1 : 0]]
    end
    assert_equal expected, left
  end

  def test_a_users_kill_pane_hook_does_not_run_for_a_program
    return unless require_program_support

    seen = {}
    check = lambda do |adapter, start|
      LibTmux::Server.start(executable: executable, timeout: 20) do |server|
        neighbor = server.new_session(name: "neighbor", command: ["/bin/cat"])
        server.hooks.set("after-kill-pane", command: "set-option -ag @killed x")
        observe = ->(label) { seen["#{adapter}, #{label}"] = [server.run(["show-options", "-gqv", "@killed"]).text, server.list_sessions.map(&:id) == [neighbor.id]] }
        token = LibTmux::Cancellation.new
        server.hooks.set("after-new-session", command: "wait-for -S created ; wait-for held")
        canceller = Thread.new do
          server.wait_for("created", timeout: 20)
          sleep 1 # The helper starts.
          token.cancel
        end
        assert_raises(LibTmux::Cancelled) { start.call(["/bin/cat"], server: server, timeout: 20, cancel: token) }
        observe.call("cancelled")
        server.run(["set-hook", "-gu", "after-new-session"])
        # The program's panes are not retained, whatever the daemon's default is.
        server.run(["set-option", "-g", "remain-on-exit", "on"])
        start.call(["/bin/cat"], server: server, timeout: 20).close
        observe.call("closed")
      ensure
        canceller&.join
        token&.close
      end
    end
    check.call("core", LibTmux.method(:start_program))
    Async { check.call("Async", LibTmux::Async.method(:start_program)) }.wait
    assert_equal %w[core Async].product(%w[cancelled closed]).to_h { |pair| [pair.join(", "), ["", true]] }, seen
  end

  def test_a_slow_kill_pane_hook_does_not_end_the_daemon
    return unless require_program_support

    outcomes = {}
    check = lambda do |adapter, start|
      Dir.mktmpdir("libtmux-ruby-program-") do |directory|
        LibTmux::Server.start(executable: executable, timeout: 20) do |server|
          %w[one two].each { |name| server.new_session(name: name, command: ["/bin/cat"]) }
          server.run(["set-option", "-g", "remain-on-exit", "on"])
          finished = File.join(directory, "finished")
          # Through tmux 3.7c, this ends a daemon whose kill-pane client is gone.
          hook = "sleep 2; echo saved; echo done >> #{Shellwords.escape(finished)}; exit 1"
          server.run(["set-hook", "-g", "after-kill-pane", "run-shell #{LibTmux::Internal::ServerOps.tmux_command([hook])}"])
          observe = lambda do |label, runs|
            wait_until("#{label}: the hook did not finish") { File.exist?(finished) && File.readlines(finished).length >= runs }
            sleep 0.3
            names = server.list_sessions.map { |session| session.display("\#{session_name}").text.chomp }
            outcomes["#{adapter}, #{label}"] = names
          rescue LibTmux::Error => error
            outcomes["#{adapter}, #{label}"] = error.class
          end
          program = start.call(["/bin/cat"], server: server, timeout: 20)
          server.run(["set-option", "-p", "-t", program.instance_variable_get(:@pane).id, "remain-on-exit", "on"])
          program.close
          observe.call("retained by the user", 1)
          server.run(["set-hook", "-g", "after-new-window", "run-shell 'exit 1'"])
          assert_raises(LibTmux::CommandError) { start.call(["/bin/cat"], server: server, timeout: 20) }
          observe.call("failed start", 2)
        end
      end
    end
    check.call("core", LibTmux.method(:start_program))
    Async { check.call("Async", LibTmux::Async.method(:start_program)) }.wait
    labels = ["retained by the user", "failed start"]
    assert_equal %w[core Async].product(labels).to_h { |pair| [pair.join(", "), %w[one two]] }, outcomes
  end

  def test_closing_a_finished_program_completes_a_users_pipe
    return unless require_program_support

    # More than the socket to the pipe's command holds while that only sleeps.
    # It reads nothing until three seconds after the program's last output.
    lengths = {}
    check = lambda do |adapter, mod|
      Dir.mktmpdir("libtmux-ruby-program-") do |directory|
        LibTmux::Server.start(executable: executable, timeout: 20) do |server|
          neighbor = server.new_session(name: "neighbor", command: ["/bin/cat"]).list_panes.first
          measure = lambda do |label, &block|
            log = File.join(directory, label)
            file = Shellwords.escape(log)
            pipe = "for i in $(seq 300); do [ -e #{file}.end ] && break; sleep 0.1; done; sleep 3; cat > #{file}.part; mv #{file}.part #{file}"
            status = block.call(pipe, "seq 1 60000; : > #{file}.end; exit 7").exit_status
            wait_until("#{label}: the pipe did not end") { File.exist?(log) }
            lengths["#{adapter}, #{label}"] = [status, File.readlines(log, chomp: true).grep(/\A\d+\z/).last, server.list_panes.map(&:id) == [neighbor.id]]
          end
          measure.call("close") do |pipe, script|
            program = mod.start_program(["/bin/sh", "-c", "read line; #{script}"], server: server, timeout: 20)
            server.run(["pipe-pane", "-t", program.instance_variable_get(:@pane).id, pipe])
            program.send_line("")
            program.wait(timeout: 20).tap { program.close }
          end
          measure.call("run") do |pipe, script|
            server.hooks.set("after-new-window", command: LibTmux::Internal::ServerOps.tmux_command(["pipe-pane", pipe]))
            mod.run_program(["/bin/sh", "-c", "sleep 0.5; #{script}"], server: server, timeout: 30)
          end
        end
      end
    end
    check.call("core", LibTmux)
    Async { check.call("Async", LibTmux::Async) }.wait
    assert_equal %w[core Async].product(%w[close run]).to_h { |pair| [pair.join(", "), [7, "60000", true]] }, lengths
  end

  def test_closing_does_not_always_wait_for_a_users_pipe
    LibTmux::Server.start(executable: executable, timeout: 20) do |server|
      next unless require_program_support(server.method(:start_program))

      neighbor = server.new_session(name: "neighbor", command: ["/bin/cat"], timeout: 20).list_panes.first
      server.hooks.set("after-new-window", command: "pipe-pane 'sleep 30'", timeout: 20)
      seconds = lambda do |&block|
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        block.call
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      end
      # The run reaches its deadline with a known result.
      result = nil
      run = seconds.call { result = LibTmux.run_program(["/bin/sh", "-c", "sleep 0.5; seq 1 60000; exit 7"], server: server, timeout: 12) }
      assert_equal 7, result.exit_status
      assert_includes 11..25, run
      # This program has no result yet.
      program = server.start_program(["/bin/sh", "-c", "seq 1 60000; exec cat"], timeout: 20)
      wait_until("the program did not print") { program.screen(timeout: 20).include?("60000") }
      assert_operator seconds.call { program.close }, :<, 12
      assert_equal [neighbor.id], server.list_panes.map(&:id)
    ensure
      program&.close
    end
  end

  def test_a_close_leaves_a_pane_that_is_replaced_at_the_last_moment
    LibTmux::Server.start(executable: executable, timeout: 20) do |server|
      next unless require_program_support(server.method(:start_program))

      neighbor = server.new_session(name: "neighbor", command: ["/bin/cat"], timeout: 20).list_panes.first
      program = server.start_program(["/bin/cat"], timeout: 20)
      pane = server.list_panes.find { |candidate| candidate.id != neighbor.id }
      pane.options.set("remain-on-exit", true)
      program.define_singleton_method(:kill_in_background) do |*arguments, **options|
        pane.respawn(command: ["/bin/cat"], kill: true, timeout: 20)
        super(*arguments, **options)
      end
      assert_nil program.close
      assert_equal "0", pane.display("\#{pane_dead}", timeout: 20).text.chomp
    ensure
      program&.close
    end
  end

  def test_a_failed_start_leaves_a_users_copy_of_its_command
    return unless require_program_support

    tmux = Shellwords.escape(executable)
    left = {}
    check = lambda do |adapter, run|
      LibTmux::Server.start(executable: executable, timeout: 20) do |server|
        server.new_session(name: "neighbor", command: ["/bin/cat"])
        server.run(["set-option", "-g", "remain-on-exit", "on"])
        copy = "#{tmux} -S #{Shellwords.escape(server.endpoint.socket_path)} split-window -d -t =neighbor: -- \#{pane_start_command}"
        # The program's own helper connects first where the start goes on.
        cases = {"preparation" => ["#{copy}; exit 1", nil], "program" => ["sleep 1; #{copy}", "#{copy}; exit 1"]}
        cases.each do |label, bodies|
          %w[after-new-session after-new-window].zip(bodies).each do |hook, body|
            server.run(["set-hook", "-g", hook, "run-shell #{LibTmux::Internal::ServerOps.tmux_command([body])}"]) if body
          end
          error = assert_raises(LibTmux::CommandError) { run.call(["/bin/true"], server: server, timeout: 20) }
          %w[after-new-session after-new-window].each { |hook| server.run(["set-hook", "-gu", hook]) }
          rows = server.run(["list-panes", "-a", "-F", "\#{session_name} \#{pane_start_command}"]).text.lines(chomp: true)
          left["#{adapter}, #{label}"] = [error.cleanup_errors, rows.grep(/program_child/).map { |row| row[/\A\w+/] }]
          server.run(["kill-pane", "-a", "-t", "=neighbor:0.0"])
        end
      end
    end
    check.call("core", LibTmux.method(:run_program))
    Async { check.call("Async", LibTmux::Async.method(:run_program)) }.wait
    expected = {"preparation" => [[], ["neighbor"]], "program" => [[], %w[neighbor neighbor]]}
    assert_equal %w[core Async].product(expected.to_a).to_h { |adapter, (label, outcome)| ["#{adapter}, #{label}", outcome] }, left
  end

  def test_a_pane_that_a_users_hook_names_after_the_program_survives
    return unless require_program_support

    # Each hook opens a pane whose command holds the new session's name, and
    # that of the program's own pane.
    tmux = Shellwords.escape(executable)
    watch = "echo watching \#{session_name} ; echo \#{pane_start_command} ; sleep 60"
    # A slow hook that prints would end a tmux 3.7 server when its client goes.
    endings = {"prints" => "echo opened", "is slow" => "sleep 2", "fails" => "exit 1"}
    outcomes = {}
    check = lambda do |adapter, start|
      LibTmux::Server.start(executable: executable, timeout: 20) do |server|
        server.new_session(name: "neighbor", command: ["/bin/cat"])
        # A pane that only ended would still be listed.
        server.run(["set-option", "-g", "remain-on-exit", "on"])
        commands = -> { server.run(["list-panes", "-a", "-F", "\#{pane_dead} \#{pane_start_command}"]).text.lines(chomp: true) }
        %w[after-new-session after-new-window].product(endings.to_a).each do |hook, (label, ending)|
          open = "#{tmux} -S #{Shellwords.escape(server.endpoint.socket_path)} split-window -d -t =neighbor: '#{watch}'"
          server.run(["set-hook", "-g", hook, "run-shell #{LibTmux::Internal::ServerOps.tmux_command(["#{open}; #{ending}"])}"])
          token = LibTmux::Cancellation.new
          begin
            # A caller that gives up during the slow hook has no reply to use.
            canceller = Thread.new do
              wait_until("the hook did not run") { commands.call.any? { |command| command.include?("watching") } }
              token.cancel if label == "is slow"
            end
            start.call(["/bin/cat"], server: server, timeout: 20, cancel: token).close
            outcome = "started"
          rescue LibTmux::Error => error
            outcome = error.class
          end
          canceller.value
          seen = commands.call
          users, others = seen.partition { |command| command.include?("watching") }
          assert users.all? { |command| command.match?(/\A0 .*program-\h{24}.*program_child/) }, users.inspect
          outcomes["#{adapter}, #{hook} #{label}"] = [outcome, users.length, others.grep(/program_child/).length]
        ensure
          token&.close
          server.run(["set-hook", "-gu", hook])
          server.run(["kill-pane", "-a", "-t", "=neighbor:0.0"])
        end
      end
    end
    check.call("core", LibTmux.method(:start_program))
    Async { check.call("Async", LibTmux::Async.method(:start_program)) }.wait
    ends = {"prints" => "started", "is slow" => LibTmux::Cancelled, "fails" => LibTmux::CommandError}
    expected = %w[core Async].product(%w[after-new-session after-new-window], ends.to_a).to_h do |adapter, hook, (label, outcome)|
      ["#{adapter}, #{hook} #{label}", [outcome, 1, 0]]
    end
    assert_equal expected, outcomes
  end

  def test_closing_ends_a_program_that_left_its_process_group
    return unless require_program_support

    Dir.mktmpdir("libtmux-ruby-program-") do |directory|
      hide = 'exec <&- >&- 2>&-; echo $$ > "$1.part"; mv "$1.part" "$1"; exec sleep 60'
      ended = {}
      close = lambda do |label, start, call|
        ready = File.join(directory, "#{label}, #{call}")
        leave = "Signal.trap('HUP', 'IGNORE'); #{call}; exec('/bin/sh', '-c', *ARGV)"
        program = start.call([RbConfig.ruby, "-e", leave, hide, "sh", ready], timeout: 20)
        wait_until("#{label}: the program did not start") { File.exist?(ready) }
        pid = Integer(File.read(ready))
        refute_equal Process.getpgid(program.instance_variable_get(:@pid)), Process.getpgid(pid)
        assert_nil program.close
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
        sleep 0.01 while running?(pid) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        ended[File.basename(ready)] = !running?(pid)
      ensure
        program&.close
        Process.kill("KILL", pid) if pid && running?(pid)
      end
      LibTmux::Server.start(executable: executable) do |server|
        %w[Process.setsid Process.setpgid(0,0)].each do |call|
          close.call("core, private daemon", ->(argv, **o) { LibTmux.start_program(argv, executable: executable, **o) }, call)
          close.call("core, borrowed daemon", server.method(:start_program), call)
          Async do
            close.call("Async, private daemon", ->(argv, **o) { LibTmux::Async.start_program(argv, executable: executable, **o) }, call)
            close.call("Async, borrowed daemon", ->(argv, **o) { LibTmux::Async.start_program(argv, server: server, **o) }, call)
          end.wait
        end
      end
      assert_equal 8, ended.length
      assert_empty ended.reject { |_, done| done }.keys, "these programs outlived close"
    end
  end

  def test_outer_exception_does_not_hide_cleanup_failure
    return unless require_program_support

    cleanup_failure = LibTmux::TransportError.new("retirement failed")
    begin
      raise "outer failure"
    rescue RuntimeError
      actual = assert_raises(LibTmux::TransportError) do
        LibTmux.start_program(["/bin/true"], executable: executable) do |program|
          original = program.method(:close)
          program.define_singleton_method(:close) do
            original.call
            raise cleanup_failure
          end
          :block_succeeded
        end
      end
      assert_same cleanup_failure, actual
    end
  end

  def test_fast_exit_keeps_literal_argv_and_final_utf8
    return unless require_program_support

    argv = [RbConfig.ruby, "-e", 'puts ARGV.map(&:inspect); puts "fin café"; exit 7', "", "a; $HOME"]
    program = LibTmux.start_program(argv, executable: executable)
    result = program.wait
    assert_equal 7, result.exit_status
    assert_nil result.signal
    assert_includes result.screen, '""'
    assert_includes result.screen, '"a; $HOME"'
    assert_includes result.screen, "fin café"
    assert_equal Encoding::UTF_8, result.screen.encoding
    assert result.frozen?
    refute_includes result.inspect, "café"
    assert_includes result.inspect, "screen_bytes="
  ensure
    program&.close
  end

  def test_wait_names_why_a_program_could_not_start
    return unless require_program_support

    Dir.mktmpdir("libtmux-ruby-program-") do |directory|
      plain = File.join(directory, "plain")
      File.write(plain, "#!/bin/sh\n", perm: 0o600)
      orphan = File.join(directory, "orphan")
      File.write(orphan, "#!#{directory}/missing\n", perm: 0o700)
      {File.join(directory, "missing") => Errno::ENOENT, orphan => Errno::ENOENT, plain => Errno::EACCES, "plain" => Errno::ENOENT}.each do |path, reason|
        LibTmux.start_program([path], executable: executable, environment: {"PATH" => directory}) do |program|
          2.times do
            failure = assert_raises(LibTmux::TransportError) { program.wait }
            assert_equal [:spawn, :not_sent], [failure.phase, failure.delivery]
            assert_equal "terminal program could not start: #{reason.new.message} (#{reason})", failure.message
          end
        end
      end
    end
  end

  def test_a_script_without_an_interpreter_line_runs_in_the_shell
    return unless require_program_support

    Dir.mktmpdir("libtmux-ruby-program-") do |directory|
      script = File.join(directory, "script")
      File.write(script, "echo ran-as-a-script\nexit 3\n", perm: 0o700)
      result = LibTmux.run_program([script], executable: executable)
      assert_equal [3, nil], [result.exit_status, result.signal]
      assert_includes result.screen, "ran-as-a-script"
    end
  end

  def test_signal_has_no_numeric_exit
    return unless require_program_support(LibTmux.method(:run_program))

    result = LibTmux.run_program(
      [RbConfig.ruby, "-e", 'Process.kill("TERM", Process.pid)'], executable: executable
    )
    assert_nil result.exit_status
    assert_equal Signal.list.fetch("TERM"), result.signal
  end

  def test_async_wait_cancellation_leaves_input_and_other_waiters_available
    Async do |task|
      next unless require_program_support(LibTmux::Async.method(:start_program))

      app = <<~'APP'
        require "io/console"
        $stdout.sync = true
        puts "Name?"
        name = STDIN.gets.chomp
        puts "Hello, #{name}! #{IO.console.winsize.join("x")}"
      APP

      captured = nil
      LibTmux::Async.start_program([RbConfig.ruby, "-e", app], executable: executable) do |program|
        captured = program
        ready = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.9
        until program.screen.lines(chomp: true).include?("Name?")
          flunk "program did not show its prompt" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > ready
        end

        cancel = LibTmux::Cancellation.new
        begin
          first = task.async { assert_raises(LibTmux::Cancelled) { program.wait(cancel: cancel) } }
          second = task.async { program.wait }
          cancel.close
          first.wait
          refute second.finished?

          program.resize(width: 50, height: 18)
          program.send_text("Ada")
          program.send_keys("Enter")
          result = second.wait
          assert_equal 0, result.exit_status
          assert_includes result.screen, "Hello, Ada! 18x50"
          assert_same result, program.wait
        ensure
          cancel.close
        end
      end

      assert_raises(LibTmux::ClosedError) { captured.screen }
    end.wait
  end

  def test_terminal_eof_does_not_complete_a_live_process
    return unless require_program_support(LibTmux.method(:run_program))

    # Ruby's own close keeps descriptors 0 to 2 open.
    app = 'trap "" HUP; echo "closed café"; exec <&- >&- 2>&-; sleep 0.2; exit 7'
    result = LibTmux.run_program(["/bin/sh", "-c", app], executable: executable)
    assert_equal 7, result.exit_status
    assert_includes result.screen, "closed café"
  end

  def test_completion_drains_output_with_linux_uppercase_postprocessing
    skip "requires Linux PTY output case conversion" unless RUBY_PLATFORM.include?("linux")

    script = 'exit 20 unless system("stty", "opost", "olcuc"); puts "final marker"; exit 7'
    argv = [RbConfig.ruby, "-e", script]
    if require_program_support(LibTmux.method(:run_program))
      result = LibTmux.run_program(argv, executable: executable, timeout: 2)
      assert_equal 7, result.exit_status
      assert_includes result.screen, "FINAL MARKER"
      refute_predicate result, :screen_truncated?
    end
    Async do
      next unless require_program_support(LibTmux::Async.method(:run_program))

      result = LibTmux::Async.run_program(argv, executable: executable, timeout: 2)
      assert_equal 7, result.exit_status
      assert_includes result.screen, "FINAL MARKER"
      refute_predicate result, :screen_truncated?
    end.wait
  end

  def test_screen_is_the_text_tmux_drew
    return unless require_program_support(LibTmux.method(:run_program))

    app = '$stdout.binmode; $stdout.write("a\xFFb\n", "tail  \n")'
    result = LibTmux.run_program([RbConfig.ruby, "-e", app], executable: executable, height: 6)
    assert_equal ["a\u{FFFD}b", "tail", "", "", "", ""], result.screen.lines(chomp: true)
  end

  def test_final_screen_is_a_bounded_valid_utf8_tail
    return unless require_program_support(LibTmux.method(:run_program))

    app = '280.times { puts "é" * 240 }; puts "fin café"'
    result = LibTmux.run_program(
      [RbConfig.ruby, "-e", app], executable: executable, width: 256, height: 100
    )
    assert_equal 0, result.exit_status
    assert_predicate result, :screen_truncated?
    assert_includes 65_535..65_536, result.screen.bytesize
    assert_predicate result.screen, :valid_encoding?
    assert_includes result.screen, "fin café"
    assert result.screen.frozen?
  end

  def test_dense_combining_cells_keep_the_same_final_tail_as_native_capture
    # tmux 3.7 takes several seconds to compose these cells.
    script = '160.times { puts ("x" + "\u{1D167}" * 7) * 256 }; puts "fin café"; exit 7'
    LibTmux::Server.start(executable: executable) do |server|
      next unless require_program_support(server.method(:start_program))

      server.start_program([RbConfig.ruby, "-e", script], width: 256, height: 100) do |program|
        result = program.wait(timeout: 20)
        capture = ["capture-pane", "-p", "-S", "-100", "-t", server.list_panes.fetch(0).id]
        assert_raises(LibTmux::CapacityError) { server.run(capture) }
        native, status = Open3.capture2(executable, "-N", "-S", server.endpoint.socket_path, *capture, binmode: true)

        assert status.success?
        assert_operator native.bytesize, :>, 1 << 20
        assert_equal 7, result.exit_status
        assert_predicate result, :screen_truncated?
        tail = native.byteslice(-65_536, 65_536).force_encoding(Encoding::UTF_8)
        refute_predicate tail, :valid_encoding?
        assert_predicate result.screen, :valid_encoding?
        assert_equal tail.scrub(""), result.screen
        assert_includes result.screen, "fin café"
      end
    end
  end

  def test_cancelled_setup_does_not_yield_an_owner
    cancel = LibTmux::Cancellation.new
    cancel.cancel
    assert_raises LibTmux::Cancelled do
      LibTmux.start_program(["/bin/true"], executable: executable, cancel: cancel) do
        flunk "cancelled launch yielded an owner"
      end
    end
  ensure
    cancel&.close
  end

  def test_async_close_retries_when_scope_reports_incomplete_retirement
    LibTmux::Server.start(executable: executable) do |server|
      Async do
        next unless require_program_support(LibTmux::Async.method(:start_program), server: server)

        neighbor = server.new_session(name: "neighbor", command: ["/bin/cat"])
        program = LibTmux::Async.start_program(["/bin/cat"], server: server)
        scope = program.instance_variable_get(:@scope)
        original = scope.method(:close)
        failed = false
        scope.define_singleton_method(:close) do
          original.call
          unless failed
            failed = true
            raise LibTmux::TransportError.new("scope retirement incomplete", phase: :retire,
              cleanup_errors: ["test request owner still pending"])
          end
        end
        failure = assert_raises(LibTmux::TransportError) { program.close }
        assert_equal ["test request owner still pending"], failure.cleanup_errors
        assert_nil program.close
        assert_nil program.close
        assert_equal [neighbor.id], server.list_sessions.map(&:id)
      end.wait
    end
  end

  def test_wait_racing_close_reports_a_typed_lifecycle_error
    # Close can win before the waiter asks tmux for the title, or before it
    # reads the supervisor's status.
    %i[guarded read_status].each do |held|
      LibTmux::Server.start(executable: executable) do |server|
        next unless require_program_support(server.method(:start_program))

        program = server.start_program(["/bin/cat"])
        reached = Queue.new
        resume_wait = Queue.new
        original = program.method(held)
        program.define_singleton_method(held) do |*arguments, **options|
          if Thread.current[:waiter]
            reached << true
            resume_wait.pop(timeout: 2) || raise("the test did not release the waiter")
          end
          original.call(*arguments, **options)
        end
        waiter = Thread.new do
          Thread.current[:waiter] = true
          program.wait(timeout: 2)
        rescue => error
          error
        end
        assert reached.pop(timeout: 1), "waiter did not reach #{held}"
        assert_nil program.close
        resume_wait << true
        assert waiter.join(2)
        assert_instance_of LibTmux::ClosedError, waiter.value, held
        assert_equal ["program is closing", :retire], [waiter.value.message, waiter.value.phase], held
      ensure
        resume_wait << true if resume_wait
        waiter&.join(2)
        program&.close
      end
    end
  end

  def test_wait_with_a_client_in_flight_reports_a_close_as_closed
    return unless require_program_support

    with_held_title_reads do |wrapper, held|
      LibTmux::Server.start(executable: wrapper) do |server|
        outcomes = {}
        argv = ["/bin/cat"]
        # Each client starts through a Ruby stand-in, which is slow under load.
        allowed = {timeout: 20}
        lose = lambda do |label, program, concurrently|
          waiter = concurrently.call do
            program.wait(timeout: 20)
          rescue => error
            error
          end
          assert held.wait_readable(20), "#{label}: the waiter started no client"
          client = held.accept
          assert_nil program.close, label
          # Closing a program that owns neither daemon nor scope leaves it running.
          client.close
          error = waiter.call
          outcomes[label] = error.is_a?(LibTmux::Error) ? [error.class, error.message, error.phase, error.delivery] : error
        ensure
          client&.close
          program.close
        end
        in_thread = ->(&wait) { Thread.new(&wait).method(:value) }
        lose.call("core, private daemon", LibTmux.start_program(argv, executable: wrapper, **allowed), in_thread)
        lose.call("core, borrowed daemon", server.start_program(argv, **allowed), in_thread)
        Async do |task|
          in_task = ->(&wait) { task.async(&wait).method(:wait) }
          lose.call("Async, private daemon", LibTmux::Async.start_program(argv, executable: wrapper, **allowed), in_task)
          lose.call("Async, borrowed daemon", LibTmux::Async.start_program(argv, server: server, **allowed), in_task)
          LibTmux::Async.open(server: server) do |scope|
            lose.call("Async, supplied scope", scope.server.start_program(argv, **allowed), in_task)
          end
        end.wait
        closed = [LibTmux::ClosedError, "program is closing", :retire]
        # The delivery shows that each client was running when the close came:
        # a cancelled one may have reached tmux, and the others got its reply.
        assert_equal({
          "core, private daemon" => [*closed, :possibly_sent], "core, borrowed daemon" => [*closed, :observed],
          "Async, private daemon" => [*closed, :possibly_sent], "Async, borrowed daemon" => [*closed, :possibly_sent],
          "Async, supplied scope" => [*closed, :observed]
        }, outcomes)
      end
    end
  end

  def test_a_close_keeps_the_evidence_of_the_request_it_cancelled
    return unless require_program_support

    LibTmux.start_program(["/bin/cat"], executable: executable) do |program|
      program.define_singleton_method(:guarded) do |*, **|
        close
        raise LibTmux::Cancelled.new("command was cancelled", phase: :read, delivery: :possibly_sent,
          cleanup_errors: ["client still pending"])
      end
      failure = assert_raises(LibTmux::ClosedError) { program.wait }
      assert_equal [:possibly_sent, ["client still pending"]], [failure.delivery, failure.cleanup_errors]
    end
  end

  def test_wait_reports_a_close_when_the_cancelled_client_ends_late
    return unless require_program_support

    late = lambda do |program|
      program.define_singleton_method(:guarded) do |*, **|
        close
        raise LibTmux::DeadlineExceeded.new("command deadline exceeded", phase: :drain, delivery: :possibly_sent)
      end
      failure = assert_raises(LibTmux::ClosedError) { program.wait(timeout: 20) }
      assert_equal ["program is closing", :possibly_sent], [failure.message, failure.delivery]
    end
    LibTmux.start_program(["/bin/cat"], executable: executable, &late)
    Async { LibTmux::Async.start_program(["/bin/cat"], executable: executable, &late) }.wait
  end

  def test_wait_keeps_a_cancellation_its_caller_asked_for_while_closing
    return unless require_program_support

    with_held_title_reads do |wrapper, held|
      LibTmux::Server.start(executable: wrapper) do |server|
        # A borrowed core server leaves the waiter's client running after the
        # close, so the caller's own token or deadline is what ends it.
        token = LibTmux::Cancellation.new
        {LibTmux::Cancelled => {timeout: 20, cancel: token}, LibTmux::DeadlineExceeded => {timeout: 2}}.each do |expected, options|
          program = server.start_program(["/bin/cat"], timeout: 20)
          waiter = Thread.new do
            program.wait(**options)
          rescue => error
            error
          end
          assert held.wait_readable(20), "the waiter started no client"
          client = held.accept
          assert_nil program.close
          token.cancel
          assert_instance_of expected, waiter.value
        ensure
          client&.close
          program&.close
        end
        Async do |task|
          program = LibTmux::Async.start_program(["/bin/cat"], server: server, timeout: 20)
          waiter = task.async do
            program.wait(timeout: 20)
          rescue => error
            error
          end
          assert held.wait_readable(20), "the waiter started no client"
          client = held.accept
          # The stopped waiter is still retiring its client when the close starts.
          waiter.stop
          assert_nil program.close
          assert_instance_of LibTmux::Cancelled, waiter.wait
        ensure
          client&.close
          program&.close
        end.wait
      ensure
        token&.close
      end
    end
  end

  def test_terminal_interrupt_is_reported_as_the_program_signal
    return unless require_program_support

    app = 'STDOUT.sync = true; puts "ready"; exec "/bin/cat"'
    LibTmux.start_program([RbConfig.ruby, "-e", app], executable: executable) do |program|
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
      until program.screen.include?("ready")
        flunk "program did not reach input" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      end
      program.send_keys("C-c")
      result = program.wait
      assert_nil result.exit_status
      assert_equal Signal.list.fetch("INT"), result.signal
    end
  end

  def test_forked_child_closes_its_descriptor_copy_without_retiring_the_program
    return unless require_program_support

    LibTmux.start_program(["/bin/cat"], executable: executable) do |program|
      pid = fork do
        begin
          program.close
          program.screen
        rescue LibTmux::ClosedError
          exit! 0
        end
        exit! 1
      end
      assert_predicate Process.waitpid2(pid).last, :success?
      program.send_text("owner still has its terminal")
      capture = program.capture_screen
      assert_instance_of LibTmux::Program::Screen, capture
      refute_predicate capture, :truncated?
      assert_predicate capture.text, :frozen?
      refute_includes capture.inspect, "owner still has its terminal"
    end
  end

  def test_cwd_and_environment_are_passed_to_the_terminal
    return unless require_program_support(LibTmux.method(:run_program))

    Dir.mktmpdir("libtmux-ruby-program-") do |directory|
      app = 'puts Dir.pwd; puts ENV.fetch("CHOICE")'
      result = LibTmux.run_program([RbConfig.ruby, "-e", app],
        executable: executable, cwd: directory, environment: {"CHOICE" => "green; $HOME"})
      assert_equal 0, result.exit_status
      assert_includes result.screen, File.realpath(directory)
      assert_includes result.screen, "green; $HOME"
    end
  end

  def test_environment_values_reach_only_the_program
    return unless require_program_support

    Dir.mktmpdir("libtmux-ruby-program-") do |directory|
      tool = File.join(directory, "libtmux-tool")
      File.write(tool, "#!/bin/sh\necho \"$PATH $SHELL $TMUX_PANE\"\n", perm: 0o700)
      preload = {"LD_PRELOAD" => "/nonexistent/library.so"}
      outcomes = {}
      check = lambda do |adapter, mod|
        LibTmux::Server.start(executable: executable, timeout: 20) do |server|
          server.new_session(name: "neighbor", command: ["/bin/cat"], width: 200, height: 24)
          run = ->(argv, environment) { rows(mod.run_program(argv, server: server, width: 200, timeout: 20, environment: environment).screen) }
          # tmux sets each of these itself.
          outcomes["#{adapter}, replaced"] = run.call(["libtmux-tool"], {"PATH" => directory, "SHELL" => "/bin/other", "TMUX_PANE" => "none"})
          # The loader warns once for each process that reads this.
          plain = server.new_session(command: ["/bin/sh", "-c", "echo ready; read line"], environment: preload, width: 200, height: 24).list_panes.first
          wait_until("the plain pane did not start") { plain.capture.text.include?("ready") }
          outcomes["#{adapter}, loader"] = run.call(["/bin/sh", "-c", "echo ready"], preload) == rows(plain.capture.text)
        end
      end
      check.call("core", LibTmux)
      Async { check.call("Async", LibTmux::Async) }.wait
      expected = {"replaced" => ["#{directory} /bin/other none"], "loader" => true}
      assert_equal %w[core Async].product(expected.to_a).to_h { |adapter, (label, outcome)| ["#{adapter}, #{label}", outcome] }, outcomes
    end
  end

  def test_the_launch_files_are_gone_before_the_program_starts
    return unless require_program_support

    # The supervisor's command names their directory.
    script = "directory=$(ps -ww -o args= -p $PPID | tr ' ' '\\n' | grep libtmux-ruby-program-); " \
      "echo \"named: ${directory:+yes}\"; ls -d \"$directory\" 2>/dev/null || echo gone"
    seen = {}
    check = ->(adapter, mod) { seen[adapter] = rows(mod.run_program(["/bin/sh", "-c", script], executable: executable, environment: {"SECRET" => "value"}, timeout: 30).screen) }
    check.call("core", LibTmux)
    Async { check.call("Async", LibTmux::Async) }.wait
    assert_equal({"core" => ["named: yes", "gone"], "Async" => ["named: yes", "gone"]}, seen)
  end

  def test_a_ruby_variable_that_the_session_unsets_stays_unset
    return unless require_program_support

    seen = {}
    with_environment("RUBYSHELL" => "/daemon") { LibTmux::Server.start(executable: executable, timeout: 20) }.tap do |server|
      server.new_session(command: ["/bin/cat"])
      server.run(["set-option", "-g", "update-environment", "RUBYSHELL"])
      with_environment("RUBYSHELL" => nil) do
        argv = ["/bin/sh", "-c", 'echo "${RUBYSHELL-unset}"']
        seen["core"] = rows(LibTmux.run_program(argv, server: server, timeout: 20).screen)
        Async { seen["Async"] = rows(LibTmux::Async.run_program(argv, server: server, timeout: 20).screen) }.wait
      end
    ensure
      server.close
    end
    assert_equal({"core" => ["unset"], "Async" => ["unset"]}, seen)
  end

  def test_ruby_variables_reach_the_application_and_not_the_supervisor
    return unless require_program_support

    Dir.mktmpdir("libtmux-ruby-program-") do |directory|
      File.write(File.join(directory, "socket.rb"), "raise LoadError, 'loaded through RUBYLIB'")
      variables = {"RUBYLIB" => directory, "RUBYOPT" => "-rno_such_library", "RUBY_BOX" => "1", "RUBYSHELL" => "",
                   "RUBY_GC_HEAP_INIT_SLOTS" => "back\\slash \"$HOME\"\nand café;"}
      # An environment can hold secrets. Store these variables, and of the rest
      # a checksum without what names the pane.
      script = <<~'SH'
        printf '%s\0' "$RUBYLIB" "$RUBYOPT" "$RUBY_BOX" "$RUBYSHELL" "$RUBY_GC_HEAP_INIT_SLOTS" > "$1.part"
        (unset TMUX TMUX_PANE; env) | LC_ALL=C sort | cksum >> "$1.part"
        mv "$1.part" "$1"; echo done; exit 5
      SH
      read = lambda do |path|
        wait_until("#{File.basename(path)} did not start") { File.exist?(path) }
        File.binread(path).split("\0", -1)
      end
      number, outcomes = 0, {}
      check = lambda do |label, run, server, factory = {server: server}, **environment|
        program, plain = ["program-#{number += 1}", "pane-#{number}"].map { |name| File.join(directory, name) }
        app = ->(path) { ["/bin/sh", "-c", script, "sh", path] }
        server.new_session(command: app.call(plain), **environment)
        result = run.call(app.call(program), timeout: 20, **factory, **environment)
        expected, actual = read.call(plain), read.call(program)
        changed = variables.keys.reject.with_index { |name, index| actual[index] == variables[name].b }
        same = expected.last == actual.last
        outcomes[label] = [result.exit_status, result.screen.lines(chomp: true).reject(&:empty?), changed, same]
      rescue LibTmux::Error => error
        outcomes[label] = "#{error.class}: #{error.message}"
      end
      check_each_place = lambda do |adapter, run|
        with_environment(variables) { LibTmux::Server.start(executable: executable, timeout: 20) }.tap do |server|
          with_environment(variables) { check.call("#{adapter}, caller", run, server, {executable: executable}) }
          check.call("#{adapter}, daemon", run, server)
        ensure
          server.close
        end
        # Bundler sets two of these variables for this process.
        with_environment(variables.transform_values { nil }) { LibTmux::Server.start(executable: executable, timeout: 20) }.tap do |server|
          server.new_session(command: ["/bin/cat"])
          check.call("#{adapter}, environment:", run, server, environment: variables)
          server.run(["set-option", "-g", "update-environment", variables.keys.join(" ")])
          with_environment(variables) { check.call("#{adapter}, update-environment", run, server) }
        ensure
          server.close
        end
      end
      check_each_place.call("core", LibTmux.method(:run_program))
      Async { check_each_place.call("Async", LibTmux::Async.method(:run_program)) }.wait
      labels = %w[core Async].product(%w[caller daemon environment: update-environment]).map { |pair| pair.join(", ") }
      assert_equal labels.to_h { |label| [label, [5, ["done"], [], true]] }, outcomes
    end
  end

  def test_owning_run_retires_when_the_wait_times_out
    return unless require_program_support(LibTmux.method(:run_program))

    assert_raises LibTmux::DeadlineExceeded do
      LibTmux.run_program(["/bin/cat"], executable: executable, timeout: 0.8)
    end
  end

  def test_startup_deadline_retires_the_delayed_version_probe
    with_delayed_binding("libtmux-version-") do |wrapper, notice, completed|
      assert_raises(LibTmux::DeadlineExceeded) do
        LibTmux.run_program(["/bin/true"], executable: wrapper, timeout: 0.6)
      end
      assert notice.wait_readable(0), "the owned daemon did not reach its binding probe"
      notice.accept.close
      refute_path_exists completed
    end
  end

  def test_async_startup_cancellation_retires_the_delayed_fence_probe
    with_delayed_binding("libtmux-fence-") do |wrapper, notice, completed|
      token = LibTmux::Cancellation.new
      Async do |parent|
        canceller = parent.async do
          raise "the owned daemon did not reach its fence probe" unless notice.wait_readable(4)
          notice.accept.close
          token.cancel
        end
        assert_raises(LibTmux::Cancelled) do
          LibTmux::Async.run_program(["/bin/true"], executable: wrapper, timeout: 4, cancel: token)
        end
        canceller.wait
        refute_path_exists completed
      ensure
        canceller&.stop
      end.wait
    ensure
      token&.close
    end
  end

  private

  def assert_program_admission(launch)
    Dir.mktmpdir("libtmux-ruby-program-") do |directory|
      marker = File.join(directory, "launched")
      argv = [RbConfig.ruby, "-e", 'File.write(ARGV.fetch(0), "started")', marker]
      if require_program_support(launch, argv: argv)
        launch.call(argv, executable: executable) { |program| assert_equal 0, program.wait.exit_status }
        assert_equal "started", File.read(marker)
      else
        refute_path_exists marker
      end
    end
  end

  # Below the minimum, exercise admission through the same public factory.
  def require_program_support(launch = LibTmux.method(:start_program), argv: ["/bin/true"], **options)
    return true if supported?

    error = assert_raises(LibTmux::UnsupportedFeatureError) do
      launch.call(argv, executable: executable, **options) { flunk "yielded a program owner" }
    end
    assert_equal [:admission, :not_sent, "program-owned"], [error.phase, error.delivery, error.expected]
    assert_match(/owned terminal programs require tmux 3\.7 or newer/, error.message)
    false
  end

  # A tmux client's arguments after its own flags, which precede the command.
  def client_command(arguments)
    arguments = arguments.drop(%w[-S -f].include?(arguments.first) ? 2 : 1) while arguments.first&.start_with?("-")
    arguments
  end

  # Adds each command in +words+ and its flags to +sent+, following the
  # branches of an if-shell, which are command lines of their own.
  def record_commands(words, names, sent)
    words.chunk { |word| (word == ";") ? :_separator : true }.each do |_, command|
      # Guards name a command that no tmux has, for its error.
      next if command.first.start_with?("libtmux-version-", "libtmux-replaced-", "libtmux-holds-")

      if (block = command.index("{"))
        record_commands(command[(block + 1)...-1], names, sent)
        command = command.first(block)
      end
      matches = names.select { |name| name.start_with?(command.first) }
      name = (matches.one? && !names.include?(command.first)) ? matches.first : command.first
      head = command.drop(1).take_while { |word| word != "--" }
      sent[name].concat(head.grep(/\A-[A-Za-z]\z/))
      next unless name == "if-shell"

      head.delete_at(head.index("-t") + 1) if head.include?("-t")
      head.grep_v(/\A-[A-Za-z]\z/).drop(1).each { |branch| record_commands(Shellwords.split(branch), names, sent) }
    end
  end

  def hold_preparation_peer
    peer = nil
    # A descriptor copy keeps the helper's read pending after the owner closes.
    trace = TracePoint.new(:return) do |event|
      next unless event.defined_class == LibTmux::Program && event.method_id == :open_candidate
      next unless event.binding.local_variable_get(:name) == "prepare"

      peer = event.return_value.fetch(1).dup
    end
    trace.enable { yield -> { peer } }
  ensure
    peer&.close
  end

  def with_environment(variables)
    saved = ENV.to_h.slice(*variables.keys)
    ENV.update(variables)
    yield
  ensure
    variables.each_key { |name| ENV[name] = saved[name] }
  end

  # A screen's rows without the empty ones below its text.
  def rows(screen)
    screen.lines(chomp: true).reverse.drop_while(&:empty?).reverse
  end

  # Yields a tmux stand-in, and a callable that arms cuts and returns how many
  # of the last ones are still unused. Each cut changes one argument, once.
  def with_cut_replies
    Dir.mktmpdir("libtmux-ruby-cut-") do |directory|
      cuts = File.join(directory, "cuts")
      tmux = LibTmuxTest::StubExecutable.write(File.join(directory, "tmux"), <<~'RUBY', TMUX_EXE: executable, CUTS: cuts)
        arguments = ARGV.dup
        if File.exist?(CUTS)
          left = Marshal.load(File.binread(CUTS))
          if (part, rest = left.first) && (index = arguments.index { |argument| argument[part] })
            arguments[index] = arguments[index].sub(part) { rest }
            File.binwrite(CUTS, Marshal.dump(left.drop(1)))
          end
        end
        exec(TMUX_EXE, *arguments)
      RUBY
      yield tmux, lambda { |list|
        unused = File.exist?(cuts) ? Marshal.load(File.binread(cuts)).length : 0
        list ? File.binwrite(cuts, Marshal.dump(list)) : FileUtils.rm_f(cuts)
        unused
      }
    end
  end

  def running?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  def wait_until(message)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 20
    until yield
      flunk message if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      sleep 0.01
    end
  end

  def with_delayed_binding(marker)
    Dir.mktmpdir("libtmux-ruby-bind-") do |directory|
      completed = File.join(directory, "completed")
      UNIXServer.open(File.join(directory, "ready")) do |notice|
        probe = {TMUX_EXE: executable, MARKER: marker, NOTICE: notice.path, COMPLETED: completed}
        wrapper = LibTmuxTest::StubExecutable.write(File.join(directory, "tmux"), <<~RUBY, **probe)
          require "socket"
          if ARGV.any? { |arg| arg.include?(MARKER) }
            UNIXSocket.open(NOTICE).close
            sleep 1.5
            File.write(COMPLETED, "probe finished")
          end
          exec(TMUX_EXE, *ARGV)
        RUBY
        yield wrapper, notice, completed
      end
    end
  end

  # Yields a tmux stand-in and a listener. Each client that reads a pane title
  # connects to the listener and starts tmux once that connection closes.
  def with_held_title_reads
    Dir.mktmpdir("libtmux-ruby-hold-") do |directory|
      UNIXServer.open(File.join(directory, "held")) do |held|
        wrapper = LibTmuxTest::StubExecutable.write(File.join(directory, "tmux"), <<~RUBY, TMUX_EXE: executable, HELD: held.path)
          require "socket"
          UNIXSocket.open(HELD, &:read) if ARGV.any? { |argument| argument.include?("pane_title") }
          exec(TMUX_EXE, *ARGV)
        RUBY
        yield wrapper, held
      end
    end
  end

  def supported?
    banner, status = Open3.capture2(executable, "-V")
    assert status.success?
    LibTmux::Internal::TmuxVersion.parse(banner.delete_prefix("tmux ").strip) >=
      LibTmux::Internal::TmuxVersion.parse("3.7")
  end

  def executable
    ENV.fetch("LIBTMUX_TEST_TMUX", "tmux")
  end
end
