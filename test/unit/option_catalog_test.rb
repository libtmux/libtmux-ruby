# frozen_string_literal: true

require_relative "../test_helper"
require "libtmux"

class OptionCatalogTest < Minitest::Test
  def setup
    assert LibTmux.const_defined?(:OptionCatalog, false),
           "libtmux exposes the tmux option and hook catalog"
    @catalog = LibTmux::OptionCatalog
  end

  def test_options_report_types_scopes_and_allowed_values
    assert_equal "3.8", @catalog.tmux_version
    history = @catalog.options.fetch("history-limit")
    assert_equal "history-limit", history.name
    assert_equal :number, history.type
    assert_equal [:session], history.scopes
    assert_equal 0..2_147_483_647, history.range
    assert_empty history.choices
    refute history.array?

    position = @catalog.options.fetch("status-position")
    assert_equal :choice, position.type
    assert_equal %w[top bottom], position.choices
    assert_nil position.range
    assert @catalog.options.fetch("command-alias").array?
    assert_equal %i[window pane], @catalog.options.fetch("remain-on-exit").scopes
    assert_equal 1_048_576, @catalog.options.fetch("input-buffer-size").range.begin
    assert_nil @catalog.options["@custom"]
  end

  def test_hooks_report_the_scope_of_each_upstream_macro
    scopes_by_name = {
      "after-new-window" => [:session],
      "client-created" => [:session],
      "pane-created" => %i[window pane],
      "window-created" => [:window],
      "window-zoomed" => [:window]
    }
    scopes_by_name.each do |name, scopes|
      hook = @catalog.hooks.fetch(name)
      assert_equal name, hook.name
      assert_equal scopes, hook.scopes
      assert_nil @catalog.options[name]
    end
    assert_nil @catalog.hooks["history-limit"]
  end

  def test_catalog_is_immutable_and_sorted_by_name
    assert_equal @catalog.options.keys.sort, @catalog.options.keys
    assert_equal @catalog.hooks.keys.sort, @catalog.hooks.keys
    assert_predicate @catalog.options, :frozen?
    assert_predicate @catalog.hooks, :frozen?

    position = @catalog.options.fetch("status-position")
    assert_predicate position, :frozen?
    assert_predicate position.name, :frozen?
    assert_predicate position.scopes, :frozen?
    assert_predicate position.choices, :frozen?
    assert position.choices.all?(&:frozen?)
  end
end
