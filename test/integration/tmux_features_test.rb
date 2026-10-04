# frozen_string_literal: true

require_relative "../test_helper"
require "libtmux/async"
require_relative "../support/tmux_fixture"
require_relative "../support/control_support"
require_relative "../support/stub_executable"

# Each optional feature is refused on the daemons that mishandle it and works
# on the others, with the refused call leaving no effect behind.
class TmuxFeaturesTest < Minitest::Test
  include LibTmuxTest::ControlSupport

  def test_public_capabilities_describe_the_bound_daemon_and_remain_immutable
    with_server do |server, fixture|
      report = server.capabilities(timeout: 0.5)
      assert_instance_of LibTmux::Capabilities, report
      assert_equal server.tmux_version, report.version
      assert_equal fixture.tmux("display-message", "-p", '#{pid}').first.to_i, report.pid
      assert_equal fixture.tmux("display-message", "-p", '#{start_time}').first.to_i,
                   report.start_time
      registry = LibTmux::Internal::Capabilities
      release = LibTmux::Internal::TmuxVersion.parse(report.version)
      assert_equal registry::CAPABILITIES.map(&:id), report.features.map(&:id)
      registry::CAPABILITIES.each do |entry|
        feature = report.feature(entry.id)
        assert_equal entry.available?(release), report.supports?(entry.id)
        assert_equal entry.available?(release), feature.supported?
        assert_equal entry.since, feature.since
        assert_equal entry.handling, feature.handling
        assert_raises(FrozenError) { feature.apis << "changed" }
        assert_predicate feature.commands, :frozen?
        feature.commands.each { |command| assert_predicate command.command, :frozen? }
      end
      registry::WORKAROUNDS.each do |entry|
        assert_equal entry.applies?(release), report.workaround(entry.id).active?
      end
      assert_raises(KeyError) { report.feature("missing") }
      assert_raises(KeyError) { report.supports?("missing") }
      assert_raises(KeyError) { report.workaround("missing") }
      assert_raises(FrozenError) { report.features.clear }
      assert_raises(FrozenError) { report.version << "changed" }
      token = LibTmux::Cancellation.new
      begin
        token.cancel
        assert_raises(LibTmux::Cancelled) { server.capabilities(cancel: token) }
        Async do |parent|
          LibTmux::Async.open(parent: parent, server: server) do |scope|
            assert_equal report.to_h, scope.server.capabilities(timeout: 0.5).to_h
            assert_raises(LibTmux::Cancelled) { scope.server.capabilities(cancel: token) }
          end
        end.wait
      ensure
        token.close
      end
      server.close
      assert_raises(LibTmux::ClosedError) { server.capabilities }
      assert_equal release.text, report.version
    end
  end

  def test_daemon_reports_accept_a_signed_start_time
    with_daemon_identity_value("start_time", "-42") do |server|
      assert_equal(-42, server.snapshot.server_info.fetch(:start_time))
      assert_equal(-42, server.capabilities.start_time)
    end
  end

  def test_daemon_reports_reject_an_oversize_pid
    with_daemon_identity_value("pid", "12345678901") do |server|
      snapshot_error = assert_raises(LibTmux::ProtocolError) { server.snapshot }
      assert_equal %i[capture observed], [snapshot_error.phase, snapshot_error.delivery]
      report_error = assert_raises(LibTmux::ProtocolError) { server.capabilities }
      assert_equal %i[decode observed], [report_error.phase, report_error.delivery]
    end
  end

  def test_control_clients_attach_only_to_tmux_3_7_and_newer
    with_server do |server, fixture|
      session = server.list_sessions.first
      if control_supported?(server)
        server.open_control(session: session.ref) do |control|
          assert_equal "ready\n",
                       control.exchange("display-message -p ready", timeout: 0.5).blocks.last.body
        end
      else
        refute require_control_support(server, session)
        Async do |parent|
          LibTmux::Async.open(parent: parent, server: server) do |scope|
            error =
              assert_raises(LibTmux::UnsupportedFeatureError) do
                scope.server.open_control(session: session.ref)
              end
            assert_equal :not_sent, error.delivery
          end
        end.wait
        pin = LibTmux::Internal::SocketIdentity.new(server.endpoint)
        begin
          refute require_control_binding(pin)
        ensure
          pin.close
        end
        assert_empty server.list_clients
      end
      assert fixture.tmux("has-session", "-t", "fixture").last.success?
    end
  end

  def test_named_buffer_deletion_and_rename_need_tmux_3_4
    with_server do |server, fixture|
      server.write_buffer(name: "keep", data: "keep")
      server.write_buffer(name: "target", data: "target")
      before = server.list_buffers.map { |buffer| buffer.fetch(:name) }.sort
      if release_before?(server, 3, 4)
        [
          -> { server.delete_buffer("target") },
          -> { server.run(%w[delete-buffer -b target]) },
          -> { server.run(%w[deleteb -b target]) },
          -> { server.run(%w[set-option -g @x 1 ; delete-buffer -b target]) },
          -> { server.run(%w[set-buffer -b target -n renamed]) }
        ].each do |attempt|
          error = assert_raises(LibTmux::UnsupportedFeatureError) { attempt.call }
          assert_equal %i[not_sent admission], [error.delivery, error.phase]
          assert_match(/requires tmux 3\.4 or newer/, error.message)
        end
        assert_equal before, server.list_buffers.map { |buffer| buffer.fetch(:name) }.sort
        assert_equal "", fixture.tmux("show-option", "-gqv", "@x").first
      else
        server.delete_buffer("target")
        assert_equal ["keep"], server.list_buffers.map { |buffer| buffer.fetch(:name) }
      end
      # Named paste-and-delete has an exact lookup on every supported release.
      server.write_buffer(name: "pasted", data: "x")
      assert server.list_panes.first.paste(buffer: "pasted", delete: true).success?
      refute_includes server.list_buffers.map { |buffer| buffer.fetch(:name) }, "pasted"
    end
  end

  # The capability registry names the public routes to each refusal; every one
  # it names for named buffer deletion must refuse below tmux 3.4, so a listed
  # route that does not reach the command guard fails here.
  def test_every_route_the_registry_names_refuses_named_buffer_deletion_before_tmux_3_4
    routes = {
      "LibTmux::Server#delete_buffer" => ->(target) { target.delete_buffer("target") },
      "LibTmux::Server#run" => ->(target) { target.run(%w[delete-buffer -b target]) },
      "LibTmux::Server#run_group" => ->(target) do
        target.run_group([%w[display-message -p x], %w[delete-buffer -b target]])
      end
    }
    named = LibTmux::Internal::Capabilities.capability("buffer-delete-named").apis
    assert_equal named.map { |name| name.sub("LibTmux::Async::", "LibTmux::") }.uniq.sort,
                 routes.keys.sort
    with_server do |server, _fixture|
      server.write_buffer(name: "target", data: "target")
      Async do |parent|
        LibTmux::Async.open(parent: parent, server: server) do |scope|
          named.each do |name|
            target = name.start_with?("LibTmux::Async::") ? scope.server : server
            attempt = routes.fetch(name.sub("LibTmux::Async::", "LibTmux::"))
            if release_before?(server, 3, 4)
              error = assert_raises(LibTmux::UnsupportedFeatureError, name) { attempt.call(target) }
              assert_equal %i[not_sent admission], [error.delivery, error.phase], name
            else
              attempt.call(target)
              server.write_buffer(name: "target", data: "target")
            end
          end
        end
      end.wait
      assert_includes server.list_buffers.map { |buffer| buffer.fetch(:name) }, "target"
    end
  end

  def test_break_out_names_the_window_and_reads_back_a_sole_pane
    with_server do |server, fixture|
      home = server.list_sessions.first
      pane =
        home.list_windows.first.list_panes.first.split(direction: :vertical, command: ["/bin/cat"])
      window = pane.break_out(session: home.ref, name: "broken")
      assert_equal "broken",
                   fixture
                     .tmux("display-message", "-p", "-t", window.id, '#{window_name}')
                     .first
                     .strip
      assert_equal [pane.id], window.list_panes.map(&:id)

      other = server.new_session(name: "other", command: ["/bin/cat"])
      second = other.new_window(name: "solo", command: ["/bin/cat"])
      sole = second.list_panes.first
      moved = sole.break_out(session: home.ref, name: "relocated")
      assert_equal "relocated",
                   fixture
                     .tmux("display-message", "-p", "-t", moved.id, '#{window_name}')
                     .first
                     .strip
      assert_includes moved.list_panes.map(&:id), sole.id
    end
  end

  # display-message fires after-display-message on every release, so identity
  # and read-back reads that used it ran a user's hook as a side effect.
  def test_identity_and_readback_reads_fire_no_display_message_hook
    with_server do |server, fixture|
      assert fixture
               .tmux(
                 "set-hook",
                 "-g",
                 "after-display-message",
                 "set-option -g @hook-display fired ; wait-for -S hook-display"
               )
               .last
               .success?
      snapshot = server.snapshot
      assert_equal snapshot.server_info.fetch(:version), server.capabilities.version
      assert_equal server.__send__(:tmux_release).text, snapshot.server_info.fetch(:version)
      home = server.list_sessions.first
      other = server.new_session(name: "other", command: ["/bin/cat"])
      other.list_windows.first.list_panes.first.break_out(session: home.ref, name: "moved")
      assert_equal "", fixture.tmux("show-option", "-gqv", "@hook-display").first

      fixture.tmux("display-message", "-p", "control")
      assert fixture.tmux("wait-for", "hook-display").last.success?
      assert_equal "fired", fixture.tmux("show-option", "-gqv", "@hook-display").first.strip
    end
  end

  def test_exact_tmux_3_7_refuses_raw_break_pane_without_effect
    with_server do |server, _fixture|
      pane = server.list_panes.first.split(direction: :vertical, command: ["/bin/cat"])
      windows = server.list_windows.map(&:id)
      if exact_release?(server, 3, 7)
        error =
          assert_raises(LibTmux::UnsupportedFeatureError) do
            server.run(["break-pane", "-d", "-s", pane.id])
          end
        assert_equal %i[not_sent admission], [error.delivery, error.phase]
        assert_equal windows, server.list_windows.map(&:id)
      else
        assert server.run(["break-pane", "-d", "-s", pane.id]).success?
        assert_equal windows.length + 1, server.list_windows.length
      end
    end
  end

  def test_exact_tmux_3_7_refuses_break_pane_over_a_control_connection_and_the_daemon_survives
    with_server do |server, fixture|
      session = server.list_sessions.first
      server.list_panes.first.split(direction: :vertical, command: ["/bin/cat"])
      next unless server.supports_control?

      windows = server.list_windows.map(&:id)
      server.open_control(session: session.ref) do |control|
        lines = ["break-pane", "breakp -d", "break-p", "display-message -p ok ; break-pane"]
        if exact_release?(server, 3, 7)
          lines.each do |line|
            error =
              assert_raises(LibTmux::UnsupportedFeatureError, line) do
                control.exchange(line, timeout: 1)
              end
            assert_equal %i[not_sent admission], [error.delivery, error.phase]
          end
          assert_equal windows, server.list_windows.map(&:id)
          assert_equal "alive\n",
                       control.exchange("display-message -p alive", timeout: 1).blocks.last.body
        else
          control.exchange("break-pane -d", timeout: 1)
          assert_equal windows.length + 1, server.list_windows.length
        end
      end
      assert fixture.tmux("has-session", "-t", "fixture").last.success?
    end
  end

  def test_exact_tmux_3_7_refuses_break_pane_over_an_async_control_connection
    with_server do |server, fixture|
      session = server.list_sessions.first
      server.list_panes.first.split(direction: :vertical, command: ["/bin/cat"])
      next unless server.supports_control? && exact_release?(server, 3, 7)

      Async do |parent|
        LibTmux::Async.open(parent: parent, server: server) do |scope|
          scope
            .server
            .open_control(session: session.ref) do |control|
              error =
                assert_raises(LibTmux::UnsupportedFeatureError) do
                  control.exchange("break-pane", timeout: 1)
                end
              assert_equal %i[not_sent admission], [error.delivery, error.phase]
              assert_equal "alive\n",
                           control.exchange("display-message -p alive", timeout: 1).blocks.last.body
            end
        end
      end.wait
      assert fixture.tmux("has-session", "-t", "fixture").last.success?
    end
  end

  def test_exact_tmux_3_7_refuses_raw_names_with_colon_or_period_like_the_typed_calls
    with_server do |server, _fixture|
      session = server.list_sessions.first
      sessions = server.list_sessions.map(&:id)
      windows = server.list_windows.map(&:id)
      raw = [
        %w[new-session -d -s a.b],
        %w[new -d -s c:d],
        %w[new-window -d -n a.b],
        %w[neww -d -n c:d],
        ["rename-window", "-t", session.id, "a.b"],
        ["renamew", "-t", session.id, "a.b"],
        ["rename-session", "-t", session.id, "a.b"],
        ["rename", "-t", session.id, "c:d"]
      ]
      if exact_release?(server, 3, 7)
        raw.each do |argv|
          error =
            assert_raises(LibTmux::UnsupportedFeatureError, argv.join(" ")) { server.run(argv) }
          assert_equal %i[not_sent admission], [error.delivery, error.phase]
        end
        assert_equal sessions, server.list_sessions.map(&:id)
        assert_equal windows, server.list_windows.map(&:id)
      else
        assert server.run(%w[new-window -d -n a.b]).success?
      end
    end
  end

  def test_session_names_with_colon_and_period_follow_the_daemon_release
    with_server do |server, fixture|
      sessions = server.list_sessions.map(&:id)
      names = %w[item.v2 item:v2]
      if exact_release?(server, 3, 7)
        names.each do |name|
          error =
            assert_raises(LibTmux::UnsupportedFeatureError) do
              server.new_session(name: name, command: ["/bin/cat"])
            end
          assert_equal %i[not_sent admission], [error.delivery, error.phase]
          assert_raises(LibTmux::UnsupportedFeatureError) do
            server.list_sessions.first.rename(name)
          end
          _, error, status = fixture.tmux("new-session", "-d", "-s", name, "/bin/cat")
          refute status.success?
          assert_includes error, "invalid session name: #{name}"
        end
        assert_equal sessions, server.list_sessions.map(&:id)
      else
        release = LibTmux::Internal::TmuxVersion.parse(server.tmux_version)
        if release < LibTmux::Internal::TmuxVersion.parse("3.7")
          session = server.new_session(name: names.first, command: ["/bin/cat"])
          assert_session_name(server, fixture, session.ref, "item_v2")
          collision =
            assert_raises(LibTmux::CommandError) do
              server.new_session(name: names.last, command: ["/bin/cat"])
            end
          assert_includes collision.result.stderr, "duplicate session: item_v2"
        else
          refs =
            names.map do |name|
              session = server.new_session(name: name, command: ["/bin/cat"])
              assert_session_name(server, fixture, session.ref, name)
              session.ref
            end
          refute_equal refs.first, refs.last
        end
      end
      plain = server.new_session(name: "plain-name", command: ["/bin/cat"])
      assert_session_name(server, fixture, plain.ref, "plain-name")
    end
  end

  def test_percentage_splits_use_the_portable_size_flag_and_raw_p_is_refused_on_3_4
    with_server do |server, _fixture|
      pane = server.list_panes.first
      assert_kind_of LibTmux::Pane,
                     pane.split(direction: :horizontal, size: "40%", command: ["/bin/cat"])
      panes = server.list_panes.length
      if exact_release?(server, 3, 4)
        error =
          assert_raises(LibTmux::UnsupportedFeatureError) do
            server.run(["split-window", "-d", "-p", "30", "-t", pane.id])
          end
        assert_equal :not_sent, error.delivery
        assert_equal panes, server.list_panes.length
      else
        assert server.run(["split-window", "-d", "-p", "30", "-t", pane.id, "/bin/cat"]).success?
        assert_equal panes + 1, server.list_panes.length
      end
    end
  end

  def test_malformed_layouts_are_refused_before_tmux_3_4_and_the_daemon_survives
    with_server do |server, fixture|
      window = server.list_windows.first
      if release_before?(server, 3, 4)
        %w[garbage zzzz,0x0].each do |layout|
          error =
            assert_raises(LibTmux::UnsupportedFeatureError) do
              server.run(["select-layout", "-t", window.id, layout])
            end
          assert_equal :not_sent, error.delivery
          assert_raises(ArgumentError) { window.select_layout(layout) }
        end
      else
        refute server.run(["select-layout", "-t", window.id, "garbage"]).success?
      end
      assert window.select_layout("tiled").success?
      assert fixture.tmux("has-session", "-t", "fixture").last.success?
    end
  end

  # JSON layouts need tmux 3.8. A saved layout is read back from the daemon, so
  # 3.8 and newer apply it and older releases refuse before dispatch.
  def test_json_layouts_apply_from_tmux_3_8_and_are_refused_before_it
    with_server do |server, fixture|
      window = server.list_windows.first
      json = '{"V":2,"L":{}}'
      if release_before?(server, 3, 8)
        error = assert_raises(LibTmux::UnsupportedFeatureError) { window.select_layout(json) }
        assert_equal :not_sent, error.delivery
        assert_match(/JSON layouts require tmux 3\.8 or newer/, error.message)
        raw =
          assert_raises(LibTmux::UnsupportedFeatureError) do
            server.run(["select-layout", "-t", window.id, json])
          end
        assert_equal :not_sent, raw.delivery
        if server.supports_control?
          layout = fixture.tmux("display-message", "-p", "-t", window.id, "\#{window_layout}").first
          server.open_control(session: server.list_sessions.first.ref) do |control|
            line = "select-layout -t #{window.id} #{json}"
            error =
              assert_raises(LibTmux::UnsupportedFeatureError) { control.exchange(line, timeout: 1) }
            assert_equal %i[not_sent admission], [error.delivery, error.phase]
            assert_equal layout,
                         fixture.tmux(
                           "display-message",
                           "-p",
                           "-t",
                           window.id,
                           "\#{window_layout}"
                         ).first
          end
        end
      else
        saved =
          fixture.tmux("display-message", "-p", "-t", window.id, "\#{window_layout}").first.strip
        assert saved.start_with?("{"), saved
        assert window.select_layout(saved).success?
      end
      assert fixture.tmux("has-session", "-t", "fixture").last.success?
    end
  end

  # With an attached xterm-256color client, 3.3a stops on refresh-client -l,
  # and 3.4 through 3.6 stop when that client leaves before its terminal
  # answers. The refusal comes first, so the fixture needs no client. The
  # releases are written out, so moving the registry fails this test.
  def test_clipboard_query_is_refused_before_tmux_3_6a
    with_server do |server, fixture|
      if %w[3.3a 3.4 3.5 3.5a 3.6].include?(server.__send__(:tmux_release).text)
        [%w[refresh-client -l], %w[refresh -l], %w[refresh-c -l]].each do |argv|
          error = assert_raises(LibTmux::UnsupportedFeatureError) { server.run(argv) }
          assert_equal :not_sent, error.delivery
        end
      else
        refute server.run(%w[refresh-client -l]).success?,
               "with no client tmux reports no current client"
      end
      assert fixture.tmux("has-session", "-t", "fixture").last.success?
    end
  end

  private

  def with_daemon_identity_value(field, value)
    LibTmuxTest::TmuxFixture.open do |fixture|
      wrapper = File.join(File.dirname(fixture.socket_path), "identity-tmux")
      LibTmuxTest::StubExecutable.write(
        wrapper,
        <<~'RUBY',
        arguments = ARGV.map do |argument|
          argument.start_with?("libtmux-identity-") ? argument.gsub("\#{#{FIELD}}", VALUE) : argument
        end
        exec CLIENT, *arguments
      RUBY
        CLIENT: fixture.executable,
        FIELD: field,
        VALUE: value
      )
      LibTmux::Server.open(socket_path: fixture.socket_path, executable: wrapper) do |server|
        yield server
      end
    end
  end

  def with_server
    LibTmuxTest::TmuxFixture.open do |fixture|
      LibTmux::Server.open(
        socket_path: fixture.socket_path,
        executable: fixture.executable
      ) { |server| yield server, fixture }
    end
  end

  def release_before?(server, major, minor)
    (server.__send__(:tmux_release).key.first(2) <=> [major, minor]).negative?
  end

  def assert_session_name(server, fixture, ref, name)
    assert_equal name, server.session(ref).snapshot.name
    output, error, status = fixture.tmux("display-message", "-p", "-t", ref.id, '#{session_name}')
    assert status.success?, error
    assert_equal "#{name}\n", output
  end

  def exact_release?(server, major, minor)
    server.__send__(:tmux_release).exactly?(major, minor)
  end
end
