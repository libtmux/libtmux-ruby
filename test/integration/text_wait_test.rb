# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/tmux_fixture"
require "libtmux/async"
require "async/notification"

class TextWaitTest < Minitest::Test
  READY = "fixture ready"
  REPLY = "Reply from the fixture"
  PROGRAM = <<~RUBY
    STDOUT.sync = true
    puts #{READY.inspect}
    STDIN.each_line do |line|
      break if line.chomp == "exit"
      puts #{REPLY.inspect} if line.chomp == "green"
    end
  RUBY

  def test_results_keep_their_constructors_private
    refute_respond_to LibTmux::TextWait::Result, :new
    refute_respond_to LibTmux::TextWait::Result, :[]
  end

  def test_completed_capture_matches_text_at_entry_even_when_a_hook_removes_the_pane
    with_pane do |server, session, pane|
      session.hooks.set("after-capture-pane", command: "kill-pane -t #{pane.id}")

      result = pane.wait_for_text(READY, interval: 4, timeout: 0.8)

      assert result.matched_at_entry
      assert_includes result.text, READY
      refute_includes server.list_panes.map(&:id), pane.id
    end
  end

  def test_capture_hook_error_on_another_pane_keeps_the_completed_screen
    with_pane do |server, session, pane|
      session.hooks.set("after-capture-pane", command: "kill-pane -t %999999")

      error = assert_raises(LibTmux::CommandError) { pane.capture(join: true) }
      assert_includes error.result.stderr, "can't find pane: %999999"

      result = pane.wait_for_text(READY, timeout: 0.8)
      assert result.matched_at_entry
      assert_includes result.text, READY
      assert_includes server.list_panes.map(&:id), pane.id
    end
  end

  def test_matches_a_distinct_reply_after_entry
    with_pane do |server, session, pane|
      refute_includes pane.capture(join: true).text, REPLY
      signal_capture(session)

      wait = -> { pane.wait_for_text(REPLY, interval: 0.03, timeout: 1) }
      with_waiting_thread(wait) do |worker|
        server.wait_for("text-wait-frame", timeout: 0.8)
        assert worker.alive?
        pane.send_text("green")
        pane.send_keys("Enter")
        result = worker.value
        refute result.matched_at_entry
        assert_includes result.text.lines(chomp: true).map(&:rstrip), REPLY
      end
    end
  end

  def test_matches_text_across_wrapped_screen_rows
    with_pane(
      program: "STDOUT.sync = true; puts #{("x" * 77 + READY).inspect}; STDIN.read"
    ) do |_server, _session, pane|
      refute_includes pane.capture.text, READY
      result = pane.wait_for_text(READY, timeout: 0.8)
      assert result.matched_at_entry
      assert_includes result.text, READY
    end
  end

  def test_a_short_deadline_preserves_one_complete_capture
    with_pane do |server, session, pane|
      options = server.options(scope: :session)
      options.set("@wait-reads", 0)
      session.hooks.set(
        "after-capture-pane",
        command: %q[set-option -gF @wait-reads '#{e|+:#{@wait-reads},1}']
      )

      error =
        assert_raises(LibTmux::DeadlineExceeded) do
          pane.wait_for_text(REPLY, interval: 3, timeout: 0.18)
        end
      assert_includes error.text, READY
      assert_equal "1", options.get("@wait-reads").raw
    end
  end

  def test_match_after_the_deadline_preserves_the_capture_and_raises
    with_pane do |server, _session, pane|
      real_clock = server.method(:monotonic)
      advance = 0
      server.define_singleton_method(:monotonic) { real_clock.call + advance }
      match =
        TracePoint.new(:c_call) do |event|
          advance = 1 if event.method_id == :include? && event.path.end_with?("/text_wait.rb")
        end

      error =
        match.enable do
          assert_raises(LibTmux::DeadlineExceeded) { pane.wait_for_text(READY, timeout: 0.4) }
        end

      assert_equal 1, advance
      assert_includes error.text, READY
    end
  end

  def test_cancellation_during_an_async_pause_preserves_text_and_advances_a_sibling
    with_pane do |server, _session, pane|
      token = LibTmux::Cancellation.new
      spawned_during_pause = 0
      threads =
        TracePoint.new(:c_call) do |event|
          if event.self == Thread && %i[new start].include?(event.method_id) &&
               caller_locations.any? { |frame| frame.base_label == "text_wait_pause" }
            spawned_during_pause += 1
          end
        end
      original_verbose = $VERBOSE
      original_warnings = Warning[:deprecated]
      _, stderr =
        capture_io do
          $VERBOSE = true
          Warning[:deprecated] = true
          threads.enable do
            Async do |parent|
              LibTmux::Async.open(parent: parent, server: server) do |scope|
                check_async_pause(scope, parent, pane, token)
              end
            end.wait
          end
        end
      assert_equal 0, spawned_during_pause
      refute_includes stderr, "Async::Task#sleep"
    ensure
      $VERBOSE = original_verbose
      Warning[:deprecated] = original_warnings
      token&.close
    end
  end

  def test_typed_input_can_match_before_the_application_reads_it
    with_pane do |_server, _session, pane|
      echo = "literal input echo"
      pane.send_text(echo)
      assert_includes pane.wait_for_text(echo, timeout: 0.8).text, echo
    end
  end

  def test_removed_pane_and_stopped_server_report_distinct_reasons
    { pane_gone: :pane, server_gone: :server }.each do |reason, target|
      with_pane do |server, _session, pane|
        error = wait_for_end(pane) { (target == :pane ? pane : server).kill }
        assert_equal reason, error.reason
        assert_includes error.text, READY
      end
    end
  end

  def test_removing_the_last_pane_leaves_a_live_server_and_a_gone_pane
    LibTmux::Server.start do |server|
      pane = server.new_session(name: "last", command: ["/bin/cat"], receipt: true).pane
      pane.kill
      assert_empty server.list_sessions

      error = assert_raises(LibTmux::PaneDied) { pane.wait_for_text(REPLY, timeout: 0.8) }
      assert_equal :pane_gone, error.reason
      assert_empty error.text
    end
  end

  def test_a_failed_capture_keeps_only_the_last_complete_screen
    with_pane do |server, _session, pane|
      release = LibTmux::Internal::TmuxVersion.parse(server.tmux_version)
      command_error_hook = release >= LibTmux::Internal::TmuxVersion.parse("3.5")
      unrelated_marker = "libtmux-identity-#{"0" * 32}-#{pane.id},0"
      if command_error_hook
        server.hooks(scope: :session).set(
          "command-error",
          command: "display-message -p #{REPLY.dump} ; run-shell -C #{unrelated_marker}"
        )
      end

      ended = wait_for_end(pane) { pane.kill }
      assert_instance_of LibTmux::PaneDied, ended
      assert_equal :pane_gone, ended.reason
      assert_includes ended.text, READY
      refute_includes ended.text, REPLY

      failed = server.run(["capture-pane", "-p", "-J", "-t", pane.id])
      refute failed.success?
      assert_equal(command_error_hook ? "#{REPLY}\n" : "", failed.text)
      assert_includes failed.stderr, "unknown command: #{unrelated_marker}\n" if command_error_hook

      missing = assert_raises(LibTmux::PaneDied) { pane.wait_for_text(REPLY, timeout: 0.8) }
      assert_equal :pane_gone, missing.reason
      assert_empty missing.text
    end
  end

  def test_a_stopped_control_client_does_not_delay_server_gone
    with_pane do |server, session, pane, fixture|
      with_stopped_control(fixture, session.id) do
        error = wait_for_end(pane) { server.kill }
        assert_equal :server_gone, error.reason
        assert_includes error.text, READY
      end
    end
  end

  def test_reports_when_a_retained_pane_process_exits
    with_pane do |_server, session, pane|
      session.list_windows.first.options.set("remain-on-exit", "on")
      pane.send_text("exit")
      pane.send_keys("Enter")

      error =
        assert_raises(LibTmux::PaneDied) { pane.wait_for_text(REPLY, interval: 0.03, timeout: 1) }
      assert_equal :pane_exited, error.reason
      assert_equal pane.capture(join: true).text, error.text
    end
  end

  def test_wait_reads_the_visible_screen_when_scrollback_exceeds_the_output_limit
    program =
      "STDOUT.write((('x' * 78) + \"\\n\") * 15_000); puts #{READY.inspect}; STDOUT.flush; STDIN.read"
    with_pane(program: program, history_limit: 16_000) do |_server, _session, pane|
      assert_raises(LibTmux::CapacityError) { pane.capture(start: "-", join: true) }
      result = pane.wait_for_text(READY, timeout: 0.8)
      assert_includes result.text, READY
    end
  end

  def test_wait_runs_only_the_capture_hook_and_includes_its_printed_text
    with_pane do |server, session, pane|
      %w[display-message list-panes show-options].each do |command|
        session.hooks.set("after-#{command}", command: "set-option -g @unexpected-#{command} yes")
      end
      session.hooks.set(
        "after-capture-pane",
        command: "display-message -p -t #{pane.id} captured-by-hook"
      )
      result = pane.wait_for_text("captured-by-hook", timeout: 0.8)
      assert_includes result.text, READY
      assert_includes result.text, "captured-by-hook"

      # Remove the guards before querying their side effects.
      %w[display-message list-panes show-options].each do |command|
        session.hooks.unset("after-#{command}")
      end
      options = server.options(scope: :session).list
      refute options.any? { |value| value.name.start_with?("@unexpected-") }
    end
  end

  def test_rejects_empty_text_and_keeps_other_timeout_errors_text_free
    with_pane do |server, _session, pane|
      assert_raises(ArgumentError) { pane.wait_for_text("") }
      assert_raises(ArgumentError) { pane.wait_for_text(nil) }
      error = assert_raises(LibTmux::DeadlineExceeded) { server.list_sessions(timeout: 0) }
      assert_nil error.text
      token = LibTmux::Cancellation.new
      token.cancel
      error = assert_raises(LibTmux::Cancelled) { pane.capture(cancel: token) }
      assert_nil error.text
    ensure
      token&.close
    end
  end

  private

  def check_async_pause(scope, parent, pane, token)
    async_pane = scope.server.pane(pane.ref)
    paused = Async::Notification.new
    pause =
      TracePoint.new(:call) do |event|
        paused.signal if event.self.equal?(async_pane) && event.method_id == :text_wait_pause
      end
    worker = nil
    pause.enable do
      worker =
        parent.async do
          async_pane.wait_for_text(REPLY, interval: 4, timeout: 2, cancel: token)
        rescue LibTmux::Cancelled => error
          error
        end
      parent.with_timeout(0.8) { paused.wait }
    end
    ticks = 0
    ticker =
      parent.async do
        3.times do
          sleep(0.01)
          ticks += 1
        end
      end
    parent.with_timeout(0.8) { ticker.wait }
    assert_equal 3, ticks
    assert worker.running?
    token.cancel
    error = parent.with_timeout(0.8) { worker.wait }
    assert_kind_of LibTmux::Cancelled, error
    assert_includes error.text, READY
    timed_out =
      assert_raises(LibTmux::DeadlineExceeded) do
        async_pane.wait_for_text(REPLY, interval: 0.03, timeout: 0.3)
      end
    assert_includes timed_out.text, READY
    assert_empty scope.server.list_clients
  end

  def with_pane(program: PROGRAM, history_limit: nil)
    LibTmuxTest::TmuxFixture.open do |fixture|
      LibTmux::Server.open(socket_path: fixture.socket_path) do |server|
        server.options(scope: :session).set("history-limit", history_limit) if history_limit
        created =
          server.new_session(
            name: "text-wait",
            command: [Gem.ruby, "-e", program],
            width: 80,
            height: 12,
            receipt: true
          )
        assert_respond_to created.pane, :wait_for_text
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.8
        until created.pane.capture(join: true).text.include?(READY)
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            flunk "fixture did not draw #{READY.inspect}"
          end
          sleep 0.01
        end
        yield server, created.entity, created.pane, fixture
      end
    end
  end

  def signal_capture(session)
    session.hooks.set("after-capture-pane", command: "wait-for -S text-wait-frame")
  end

  def observe_pause(token, &signal)
    reader = token.reader
    wait_readable = reader.method(:wait_readable)
    reader.define_singleton_method(:wait_readable) do |timeout|
      signal.call
      wait_readable.call(timeout)
    end
  end

  def with_waiting_thread(operation)
    worker = Thread.new(&operation)
    yield worker
  ensure
    if worker&.alive?
      worker.kill
      worker.join
    end
  end

  def wait_for_end(pane)
    token = LibTmux::Cancellation.new
    paused = Queue.new
    observe_pause(token) { paused << true }
    wait =
      lambda do
        pane.wait_for_text(REPLY, interval: 0.03, timeout: 0.8, cancel: token)
      rescue LibTmux::PaneDied => error
        error
      end
    with_waiting_thread(wait) do |worker|
      assert paused.pop(timeout: 0.7), "text wait did not complete its first read"
      yield
      worker.value
    end
  ensure
    token&.close
  end

  def with_stopped_control(fixture, session_id)
    child_input, keep_open = IO.pipe
    output, child_output = IO.pipe
    pid =
      Process.spawn(
        fixture.executable,
        "-S",
        fixture.socket_path,
        "-C",
        "attach-session",
        "-t",
        session_id,
        in: child_input,
        out: child_output,
        err: child_output
      )
    child_input.close
    child_output.close
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.7
    response = +""
    until response.include?("%session-changed #{session_id} ")
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert remaining.positive? && output.wait_readable(remaining), "control client did not attach"
      response << output.readpartial(4096)
    end
    Process.kill("STOP", pid)
    assert Process.waitpid2(pid, Process::WUNTRACED).last.stopped?
    yield
  ensure
    begin
      if pid && !Process.waitpid(pid, Process::WNOHANG)
        Process.kill("KILL", pid)
        Process.waitpid(pid)
      end
    rescue Errno::ESRCH, Errno::ECHILD
      # The owned control client has already exited.
    ensure
      [child_input, keep_open, output, child_output].compact.each do |io|
        io.close unless io.closed?
      end
    end
  end
end
