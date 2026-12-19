# frozen_string_literal: true

require "set"
require_relative "../test_helper"
require_relative "../../gems/libtmux/lib/libtmux/source_query"
require_relative "../../gems/libtmux/lib/libtmux/snapshot"

class SourceQueryTest < Minitest::Test
  class Source
    attr_reader :calls

    def initialize(snapshot)
      @snapshot = snapshot
      @calls = []
    end

    def snapshot(**options)
      @calls << options
      @snapshot
    end
  end

  def test_plan_has_no_io_and_local_modes_capture_once_without_restricting_relations
    rows = {window: [{id: "@1"}], pane: [
      {id: "%1", window_id: "@1", index: "0", current_command: "cat"},
      {id: "%2", window_id: "@1", index: "1", current_command: "nvim"}
    ]}
    graph = LibTmux::Snapshot.__send__(:new, rows: rows, binding_key: "binding",
      started_at: 1.0, finished_at: 2.0, reads: [], server_info: {})
    source = Source.new(graph)

    auto_plan = LibTmux::Internal::SourceQuery.new(:pane, where: {current_command: "nvim"}, pushdown: :auto)
    explanation = auto_plan.explain
    assert_equal({"dialect" => "tmux-filter-v1", "format" => '#{==:#{pane_current_command},nvim}'}, explanation.fetch(:pushed))
    assert_nil explanation.fetch(:residual)
    assert explanation.fetch(:executable)
    assert_empty explanation.fetch(:rejected_optimization_reasons)
    assert_equal :full_graph, explanation.fetch(:capture)
    assert explanation.frozen?
    assert_empty source.calls

    never_plan = LibTmux::Internal::SourceQuery.new(:pane, where: {current_command: "nvim"}, pushdown: :never)
    assert_nil never_plan.explain.fetch(:pushed)
    refute_nil never_plan.explain.fetch(:residual)
    assert_empty never_plan.explain.fetch(:rejected_optimization_reasons)

    [auto_plan, never_plan].each do |plan|
      before = source.calls.size
      result = plan.execute(source, timeout: 0.5)
      assert_equal before + 1, source.calls.size
      assert_equal ["%2"], result.map(&:id)
      assert_equal ["%1", "%2"], result.one.window.panes.map(&:id)
      result.to_a
      result.where(index: 1).one
      assert_equal before + 1, source.calls.size
    end
    refute_empty LibTmux::Internal::SourceQuery.new(:pane, where: {}, pushdown: :auto).explain.fetch(:rejected_optimization_reasons)
  end

  def test_compiler_handles_escaping_nullables_compounds_and_residuals
    escaped = LibTmux::Internal::SourceQuery.new(:pane, where: {title: "a#b,c:d;e"}).explain
    assert_equal '#{==:#{pane_title},a##b#,c:d;e}', escaped.dig(:pushed, "format")
    assert_nil escaped.fetch(:residual)

    ["a{b}", "a}b", "a\nb", "a\rb", "a\0b"].each do |unsafe|
      plan = LibTmux::Internal::SourceQuery.new(:pane, where: {title: unsafe}).explain
      assert_nil plan.fetch(:pushed), "expected #{unsafe.inspect} to stay residual"
      refute_nil plan.fetch(:residual)
      refute_empty plan.fetch(:rejected_optimization_reasons)
    end

    partial = LibTmux::Internal::SourceQuery.new(:pane, where: {active: true, title: {contains: "logs"}}).explain
    assert_equal '#{==:#{pane_active},1}', partial.dig(:pushed, "format")
    assert_equal({"title" => {"contains" => "logs"}}, partial.dig(:residual, "where"))
    assert partial.fetch(:executable)
    refute_empty partial.fetch(:rejected_optimization_reasons)

    nullable_lt = LibTmux::Internal::SourceQuery.new(:pane, where: {dead_status: {lt: 5}}).explain
    assert_equal '#{&&:#{!=:#{pane_dead_status},},#{e|<:#{pane_dead_status},5}}', nullable_lt.dig(:pushed, "format")
    assert_nil nullable_lt.fetch(:residual)

    nullable_nil = LibTmux::Internal::SourceQuery.new(:pane, where: {dead_status: nil}).explain
    assert_equal '#{==:#{pane_dead_status},}', nullable_nil.dig(:pushed, "format")

    empty_text_nullable = LibTmux::Internal::SourceQuery.new(:pane, where: {current_path: ""}).explain
    assert_nil empty_text_nullable.fetch(:pushed)
    refute_nil empty_text_nullable.fetch(:residual)

    negated = LibTmux::Internal::SourceQuery.new(:pane, where: {not: {active: true}}).explain
    assert_equal '#{==:#{==:#{pane_active},1},0}', negated.dig(:pushed, "format")

    or_pushable = LibTmux::Internal::SourceQuery.new(:pane, where: {or: [{index: 0}, {index: 1}]}).explain
    assert_equal '#{||:#{==:#{pane_index},0},#{==:#{pane_index},1}}', or_pushable.dig(:pushed, "format")

    or_partial = LibTmux::Internal::SourceQuery.new(:pane, where: {or: [{index: 0}, {title: {contains: "x"}}]}).explain
    assert_nil or_partial.fetch(:pushed)
    refute_nil or_partial.fetch(:residual)

    empty_and = LibTmux::Internal::SourceQuery.new(:pane, where: {and: []}).explain
    assert_nil empty_and.fetch(:pushed)
    assert_equal({"and" => []}, empty_and.dig(:residual, "where"))

    empty_or = LibTmux::Internal::SourceQuery.new(:pane, where: {or: []}).explain
    assert_nil empty_or.fetch(:pushed)
    assert_equal({"or" => []}, empty_or.dig(:residual, "where"))

    not_partial = LibTmux::Internal::SourceQuery.new(:pane, where: {not: {active: true, title: {contains: "x"}}}).explain
    assert_nil not_partial.fetch(:pushed)
    assert_equal({"not" => {"active" => {"equals" => true}, "title" => {"contains" => "x"}}},
      not_partial.dig(:residual, "where"))

    huge = LibTmux::Internal::SourceQuery.new(:pane, where: {title: "x" * 5000}).explain
    assert_nil huge.fetch(:pushed)
    assert_includes huge.fetch(:rejected_optimization_reasons).first, "byte limit"

    relation = LibTmux::Internal::SourceQuery.new(:pane, where: {window: {is: {name: "work"}}}).explain
    assert_nil relation.fetch(:pushed)
    refute_nil relation.fetch(:residual)
  end

  def test_invalid_criteria_and_required_pushdown_are_rejected_before_acquisition
    source = Source.new(nil)
    assert_raises(LibTmux::InvalidFilterError) do
      LibTmux::Internal::SourceQuery.new(:pane, where: {active: "0"}, pushdown: :auto).execute(source)
    end
    assert_raises(ArgumentError) { LibTmux::Internal::SourceQuery.new(:pane, where: {}, pushdown: :sometimes) }

    required_ok = LibTmux::Internal::SourceQuery.new(:pane, where: {index: {gt: 2}}, pushdown: :required)
    assert required_ok.explain.fetch(:executable)
    assert_equal '#{e|>:#{pane_index},2}', required_ok.explain.dig(:pushed, "format")

    required_partial = LibTmux::Internal::SourceQuery.new(:pane, where: {active: true, title: {contains: "x"}}, pushdown: :required)
    refute required_partial.explain.fetch(:executable)
    assert_raises(LibTmux::UnsupportedFeatureError) { required_partial.execute(source) }

    required_empty = LibTmux::Internal::SourceQuery.new(:pane, where: {}, pushdown: :required)
    refute required_empty.explain.fetch(:executable)
    assert_raises(LibTmux::UnsupportedFeatureError) { required_empty.execute(source) }

    assert_empty source.calls
    private_plan = LibTmux::Internal::SourceQuery.new(:pane, where: {current_path: "private-secret"})
    refute_includes private_plan.inspect, "private-secret"
    assert_raises(LibTmux::InvalidFilterError) do
      LibTmux::Internal::SourceQuery.new(:pane, where: LibTmux::WindowWhere.build({}), pushdown: :never)
    end
  end

  def test_execute_uses_pushdown_branch_preflights_all_panes_and_rejects_pane_filter
    rows = {window: [{id: "@1"}], pane: [
      {id: "%1", window_id: "@1", index: "0", active: "1", title: "keep logs"},
      {id: "%2", window_id: "@1", index: "1", active: "0", title: "other"}
    ]}
    graph = LibTmux::Snapshot.__send__(:new, rows: rows, binding_key: "binding",
      started_at: 1.0, finished_at: 2.0, reads: [], server_info: {})
    source = Class.new do
      attr_reader :filters

      def initialize(snapshot)
        @snapshot = snapshot
        @filters = []
      end

      private

      def snapshot_with_filter(pane_filter:, **)
        @filters << pane_filter
        [@snapshot, Set["%1"]]
      end
    end.new(graph)

    plan = LibTmux::Internal::SourceQuery.new(:pane, where: {active: true, title: {contains: "logs"}}, pushdown: :auto)
    assert_raises(ArgumentError) { plan.execute(source, pane_filter: "1") }
    assert_raises(ArgumentError) { plan.execute(source, pane_filter: nil) }
    assert_empty source.filters

    result = plan.execute(source, timeout: 0.5)
    assert_equal ['#{==:#{pane_active},1}'], source.filters
    assert_equal ["%1"], result.map(&:id)
    assert_equal ["%1", "%2"], result.one.window.panes.map(&:id)

    bad_rows = {window: [{id: "@1"}], pane: [
      {id: "%1", window_id: "@1", index: "0", active: "1", title: "ok"},
      {id: "%2", window_id: "@1", index: "1", active: "0", title: "bad\xFF".b}
    ]}
    bad_graph = LibTmux::Snapshot.__send__(:new, rows: bad_rows, binding_key: "binding",
      started_at: 1.0, finished_at: 2.0, reads: [], server_info: {})
    bad_source = source.class.new(bad_graph)
    bad_plan = LibTmux::Internal::SourceQuery.new(:pane, where: {title: "ok"}, pushdown: :auto)
    assert_raises(LibTmux::FieldDecodeError) { bad_plan.execute(bad_source) }
  end
end
