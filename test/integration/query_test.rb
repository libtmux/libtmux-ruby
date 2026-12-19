# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/tmux_fixture"
require "libtmux"

class QueryIntegrationTest < Minitest::Test
  def test_explicit_source_queries_match_local_captures_and_keep_complete_relations
    source_type = Class.new(LibTmux::Server) do
      attr_reader :calls

      def run(...)
        @calls = (@calls || 0) + 1
        super
      end
    end
    LibTmuxTest::TmuxFixture.open do |fixture|
      source_type.open(socket_path: fixture.socket_path) do |server|
        window = server.list_windows.fetch(0)
        window.split(direction: :horizontal, command: ["/bin/cat"])
        before = server.calls
        explanation = server.explain_panes(where: {index: {gte: 1}}, pushdown: :auto)
        assert_equal before, server.calls
        assert_nil explanation.fetch(:pushed)
        assert_raises(LibTmux::UnsupportedFeatureError) { server.search_panes(where: {}, pushdown: :required) }
        assert_raises(LibTmux::InvalidFilterError) { server.search_panes(where: {active: "0"}) }
        assert_raises(ArgumentError) { server.search_panes { false } }
        assert_raises(ArgumentError) { server.explain_panes { false } }
        assert_raises(ArgumentError) { server.snapshot { nil } }
        assert_raises(ArgumentError) { server.list_panes { nil } }
        assert_raises(ArgumentError) { server.list_windows { nil } }
        assert_raises(ArgumentError) { server.list_sessions { nil } }
        assert_equal before, server.calls

        expression = LibTmux::PaneWhere.build(index: {gte: 1})
        local = server.snapshot.panes.where(expression)
        result = server.search_panes(where: LibTmux::FilterExpr.from_json(expression.to_json), pushdown: :auto)
        assert_equal local.map(&:ref), result.map(&:ref)
        assert_equal [0, 1], result.one.window.panes.map(&:index)
        assert_equal local.map(&:ref), server.search_panes(where: expression, pushdown: :never).map(&:ref)
        reads = server.calls
        assert result.one.active? == true || result.one.active? == false
        result.one.window.panes.select(&:active?).one
        result.map(&:title)
        result.where(index: {in: [1]}).exists?
        assert_equal reads, server.calls
        server.close
        assert_equal [0, 1], result.one.window.panes.map(&:index)
      end
    end
  end

  def test_target_coercion_display_send_line_and_redacted_server_inspect
    LibTmuxTest::TmuxFixture.open do |fixture|
      LibTmux::Server.open(socket_path: fixture.socket_path) do |server|
        inspected = server.inspect
        assert_includes inspected, "LibTmux::Server"
        refute_includes inspected, fixture.socket_path
        snap = server.snapshot
        pane_rec = snap.panes.one
        pane = server.pane(pane_rec)
        assert_instance_of LibTmux::Pane, pane
        assert_equal "#{pane.id}\n", server.display('#{pane_id}', target: pane).text
        assert_equal "#{pane.id}\n", server.display('#{pane_id}', target: pane_rec).text
        assert_equal "#{pane.id}\n", server.display('#{pane_id}', target: pane.ref).text
        error = assert_raises(ArgumentError) { server.display('#{pane_id}', target: pane.id) }
        assert_match(/EntityRef, handle, or snapshot record, got String/, error.message)
        assert_raises(ArgumentError) { server.display('#{pane_id}') { nil } }
        assert_raises(ArgumentError) { server.write_buffer(name: "b", data: "x") { nil } }
        assert_raises(ArgumentError) { server.read_buffer("b") { nil } }
        assert_raises(ArgumentError) { server.delete_buffer("b") { nil } }
        assert_raises(ArgumentError) { server.list_buffers { nil } }
        assert_raises(ArgumentError) { server.list_clients { nil } }
        assert_raises(ArgumentError) { server.run_group([["display-message", "-p", "ok"]]) { nil } }
        assert_raises(ArgumentError) { server.pane("not-a-ref") }

        client_snap = server.snapshot(clients: true).clients.first
        if client_snap
          assert_raises(LibTmux::UnsupportedFeatureError) { server.display('#{pane_id}', target: client_snap) }
        end

        session = server.list_sessions.first
        assert_raises(ArgumentError) { session.environment("X") { nil } }
        assert_raises(ArgumentError) { session.set_environment("X", "1") { nil } }
        assert_raises(ArgumentError) { session.unset_environment("X") { nil } }

        shell = server.new_session(name: "line-test", command: ["/bin/sh"], receipt: true).pane
        assert shell.send_line("echo ws1-ok;").success?
        assert_includes shell.wait_for_text("ws1-ok;").text, "ws1-ok;"
        assert shell.send_text("echo ws1-enter", enter: true).success?
        assert_includes shell.wait_for_text("ws1-enter").text, "ws1-enter"
      end
    end
  end
end
