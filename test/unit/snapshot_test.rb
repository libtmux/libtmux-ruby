# frozen_string_literal: true

require_relative "../test_helper"
require "libtmux"
require "libtmux/snapshot" if File.exist?(File.expand_path("../../gems/libtmux/lib/libtmux/snapshot.rb", __dir__))
require "libtmux/capture" if File.exist?(File.expand_path("../../gems/libtmux/lib/libtmux/capture.rb", __dir__))

class SnapshotTest < Minitest::Test
  def test_graph_owns_values_orders_numeric_ids_and_retains_link_occurrences
    rows = graph_rows
    name = rows.fetch(:session).first.fetch(:name)
    capture = build(rows)
    name.replace("changed")
    rows.fetch(:pane).clear

    assert capture.frozen?
    assert_equal ["@2", "@10"], capture.windows.map(&:id)
    assert_equal ["%2", "%10"], capture.panes.map(&:id)
    session = capture.sessions.one
    assert_equal "session", session.name
    assert session.name.frozen?
    assert_equal [2, 5, 10], session.window_links.map(&:index)
    assert_equal ["@2", "@2", "@10"], session.windows.map(&:id)
    assert_same session.windows.first, session.windows.to_a.fetch(1)
    assert_equal ["%10", "%2"], capture.windows.first.panes.map(&:id)
    assert_equal 2, capture.windows.first.window_links.size
    assert_same capture.windows.first, capture.panes.first.window
    assert_same capture.panes.first, capture.windows.first.active_pane
    assert_same capture.windows.first, session.current_window
    assert_same session, session.window_links.first.session
    assert_same capture.windows.first, session.window_links.first.window
    assert_equal 2, capture.panes.select { |pane| pane.id == "%2" }.one.window.panes.size
    refute_respond_to capture.windows.first, :index
    refute_respond_to capture.windows.first, :session
    refute_respond_to capture.windows.first, :active?
    assert capture.panes.first.active?
    assert capture.panes.first.raw(:title).frozen?
    assert_equal Encoding::BINARY, capture.panes.first.raw(:title).encoding
  end

  def test_record_equality_is_capture_scoped_and_refs_are_binding_scoped
    first = build(graph_rows)
    second = build(graph_rows)
    foreign = build(graph_rows, binding_key: "different")
    refute_equal first.panes.first, second.panes.first
    assert_equal first.panes.first.ref, second.panes.first.ref
    refute_equal first.panes.first.ref, foreign.panes.first.ref
    assert_same first.panes.first, first.resolve(second.panes.first.ref)
    assert_raises(LibTmux::TargetNotFoundError) { first.resolve(foreign.panes.first.ref) }
    assert_equal 3, first.window_links.map(&:ref).uniq.size
    assert_same first.window_links.first, first.resolve(first.window_links.first.ref)
  end

  def test_conflicting_rows_broken_edges_and_duplicate_placement_are_refused
    rows = graph_rows
    rows[:window] << rows[:window].first.merge(name: "conflict")
    assert_raises(LibTmux::InconsistentSnapshotError) { build(rows) }
    rows = graph_rows
    rows[:pane].first[:window_id] = "@404"
    assert_raises(LibTmux::InconsistentSnapshotError) { build(rows) }
    rows = graph_rows
    rows[:window_link] << rows[:window_link].first.merge(window_id: "@2")
    assert_raises(LibTmux::InconsistentSnapshotError) { build(rows) }
    rows = graph_rows
    rows[:window] << rows[:window].first.dup
    rows[:pane] << rows[:pane].first.dup
    assert_equal 2, build(rows).windows.size
  end

  def test_record_inspect_is_redacted_and_to_h_skips_unloaded_fields
    rows = graph_rows
    rows[:pane].first[:title] = "secret-title".b
    capture = build(rows)
    pane = capture.panes.one(id: "%2")
    inspected = pane.inspect
    assert_includes inspected, "PaneSnapshot"
    assert_includes inspected, 'id="%2"'
    refute_includes inspected, "secret-title"
    hash = pane.to_h
    assert hash.frozen?
    assert_equal "%2", hash.fetch(:id)
    assert_equal "secret-title", hash.fetch(:title)
    partial = build({pane: [{id: "%1", window_id: "@1", index: "0"}]})
    partial_pane = partial.panes.one
    assert_equal({id: "%1", window_id: "@1", index: 0}, partial_pane.to_h)

    rows[:pane].first[:title] = "bad\xFF".b
    invalid = build(rows).panes.one(id: "%2")
    assert_raises(LibTmux::FieldDecodeError) { invalid.to_h }
  end

  def test_captured_record_and_entity_ref_support_coverage_safe_pattern_matching
    partial = build({pane: [{id: "%1", window_id: "@1", index: "0"}]})
    pane = partial.panes.one
    matched = case pane
    in {id: "%1", index: 0}
      true
    else
      false
    end
    assert matched
    assert_equal({}, pane.deconstruct_keys([:nonexistent]))
    assert_raises(LibTmux::IncompleteSnapshotError) { pane.deconstruct_keys([:title]) }
    assert_equal({id: "%1", window_id: "@1", index: 0}, pane.deconstruct_keys(nil))
    assert pane.deconstruct_keys([:id]).frozen?

    unsupported = build(graph_rows, coverage: {pane: {fields: {title: :unsupported}}}).panes.one(id: "%2")
    assert_equal({id: "%2"}, unsupported.deconstruct_keys([:id]))
    assert_raises(LibTmux::UnsupportedFeatureError) { unsupported.deconstruct_keys([:title]) }

    bad_rows = graph_rows
    bad_rows[:pane].first[:title] = "bad\xFF".b
    invalid = build(bad_rows).panes.one(id: "%2")
    assert_equal({id: "%2"}, invalid.deconstruct_keys([:id]))
    assert_raises(LibTmux::FieldDecodeError) { invalid.deconstruct_keys([:title]) }

    option = LibTmux::OptionValue.__send__(:new, name: "@k", index: nil, raw: "v", inherited: false, array: false, present: true)
    assert_equal({name: "@k", present: true}, option.deconstruct_keys([:name, :present]))
    assert option.deconstruct_keys(nil).frozen?
    assert_equal({name: "@k", index: nil, raw: "v", inherited: false, array: false, present: true}, option.deconstruct_keys(nil))

    ref = pane.ref
    assert_equal({kind: :pane, id: "%1"}, ref.deconstruct_keys([:kind, :id]))
    assert ref.deconstruct_keys([:id]).frozen?
    assert_equal({binding_key: "binding", kind: :pane, id: "%1", session_id: nil, index: nil}, ref.deconstruct_keys(nil))
  end

  def test_buffer_and_client_info_inspect_redact_sensitive_fields
    buffer = LibTmux::BufferInfo.__send__(:new, name: "secret-buffer", size: 42)
    assert_includes buffer.inspect, "size=42"
    refute_includes buffer.inspect, "secret-buffer"

    client = LibTmux::ClientInfo.__send__(:new, name: "/dev/pts/secret", pid: 123, created: 99,
      tty: "/dev/pts/secret", session_id: "$1", control: true)
    assert client.control?
    assert_includes client.inspect, "pid=123"
    assert_includes client.inspect, "control=true"
    refute_includes client.inspect, "secret"
  end

  def test_invalid_text_keeps_raw_bytes_without_hiding_unrelated_fields
    rows = graph_rows
    rows[:pane].first[:title] = "bad\xFF\n:#{123}".b
    capture = build(rows)
    pane = capture.panes.first
    assert_equal 4, pane.index
    assert_equal "bad\xFF\n:123".b, pane.raw(:title)
    error = assert_raises(LibTmux::FieldDecodeError) { pane.title }
    refute_includes error.message, "bad"
    assert_equal :complete, pane.__send__(:field_coverage, :title)
    rows = graph_rows
    rows[:pane].first[:index] = "2.0"
    assert_raises(LibTmux::FieldDecodeError) { build(rows) }
    rows[:pane].first[:index] = "4294967296"
    assert_raises(LibTmux::FieldDecodeError) { build(rows) }
    rows[:pane].first[:index] = "2"
    rows[:pane].first[:active] = "true"
    assert_raises(LibTmux::FieldDecodeError) { build(rows) }
  end

  def test_coverage_distinguishes_absent_empty_unloaded_incomplete_and_unsupported
    full = build(graph_rows)
    assert_nil full.panes.first.dead_status
    empty = build({session: [], window: [], pane: [], window_link: []})
    assert_empty empty.panes
    partial = build({pane: [{id: "%1", window_id: "@1", index: "0"}]})
    pane = partial.panes.one
    assert_equal :unloaded, pane.__send__(:field_coverage, :title)
    assert_equal :unloaded, pane.__send__(:relation_coverage, :window)
    assert_raises(LibTmux::IncompleteSnapshotError) { pane.window }
    assert_raises(LibTmux::IncompleteSnapshotError) { pane.title }
    assert_raises(LibTmux::IncompleteSnapshotError) { partial.windows }
    unavailable = build(graph_rows, coverage: {pane: {fields: {title: :unsupported}}, window: {relations: {panes: :incomplete}}})
    assert_raises(LibTmux::UnsupportedFeatureError) { unavailable.panes.first.title }
    assert_raises(LibTmux::IncompleteSnapshotError) { unavailable.windows.first.panes }
    no_children = build({window: [{id: "@0"}], pane: []})
    assert_nil no_children.windows.one.active_pane
  end

  def test_catalog_is_explicit_typed_and_deeply_frozen
    build(graph_rows)
    catalog = LibTmux::Internal::Catalog
    field = catalog.entity(:pane).fields.fetch(:current_command)
    assert_equal "currentCommand", field.wire_name
    assert_equal "pane.current_command", field.id
    assert_equal "pane_current_command", field.format
    assert_equal :text, field.type
    assert field.frozen?
    assert field.operators.frozen?
    assert catalog.entity(:pane).fields.frozen?
    assert_equal 255, catalog.entity(:pane).fields.fetch(:dead_status).max
    refute catalog.entity(:window).fields.key?(:index)
    refute catalog.entity(:window).relations.key?(:session)
    # Nullability alone must not turn a legitimate empty text value into absence.
    optional_text = catalog.entity(:pane).fields.fetch(:title).with(nullable: true)
    assert_equal "", build(graph_rows).panes.first.__send__(:decode, optional_text, "".b)
  end

  def test_declared_coverage_cannot_invent_missing_values_or_relations
    partial = build({pane: [{id: "%1", window_id: "@1", index: "0"}]},
      coverage: {pane: {fields: {title: :complete}, relations: {window: :complete}}})
    pane = partial.panes.one
    assert_equal :unloaded, pane.__send__(:field_coverage, :title)
    assert_equal :unloaded, pane.__send__(:relation_coverage, :window)
    assert_raises(LibTmux::IncompleteSnapshotError) { pane.title }
    assert_raises(LibTmux::IncompleteSnapshotError) { pane.window }
    observed = build({client: [{name: "control", pid: "1", created: "2", session_id: ""}]})
    assert_nil observed.clients.one.session
    assert_raises(LibTmux::UnsupportedFeatureError) { observed.clients.one.ref }
    per_record = build(graph_rows, coverage: {pane: {records: {"%2" => {fields: {title: :unsupported}}}}})
    assert_raises(LibTmux::UnsupportedFeatureError) { per_record.panes.first.title }
    assert_equal "sibling", per_record.panes.to_a.last.title
  end

  def test_mid_batch_no_current_target_retries_as_inconsistent_snapshot
    fail_status = Struct.new(:success?).new(false)
    calls = 0
    fake_server = Object.new
    fake_server.define_singleton_method(:run) do |argv, **_options|
      calls += 1
      LibTmux::CommandResult.new(stdout: "partial".b, stderr: "no current target\n".b,
        status: fail_status, elapsed_seconds: 0.01, pid: nil, argv: argv)
    end
    capture = LibTmux::Internal::Capture.new(fake_server, binding_key: "binding")
    error = assert_raises(LibTmux::InconsistentSnapshotError) { capture.call }
    assert_equal :observed, error.delivery
    assert_equal :capture, error.phase
    assert_equal 2, calls

    # Cancellation during attempt 1 must report :observed, not :not_sent.
    cancelled = false
    token = Object.new
    token.define_singleton_method(:cancelled?) { cancelled }
    token.define_singleton_method(:reader) { nil }
    cancel_server = Object.new
    cancel_server.define_singleton_method(:run) do |argv, **_options|
      cancelled = true
      LibTmux::CommandResult.new(stdout: "partial".b, stderr: "no current target\n".b,
        status: fail_status, elapsed_seconds: 0.01, pid: nil, argv: argv)
    end
    cancel_error = assert_raises(LibTmux::Cancelled) do
      LibTmux::Internal::Capture.new(cancel_server, binding_key: "binding").call(cancel: token)
    end
    assert_equal :observed, cancel_error.delivery
    assert_equal :capture, cancel_error.phase

    # Partial mid-batch bytes must count against max_bytes before retry.
    cap_error = assert_raises(LibTmux::CapacityError) { capture.call(max_bytes: 10) }
    assert_equal :observed, cap_error.delivery
    assert_equal :capture, cap_error.phase
  end

  def test_fallback_filtered_ids_records_read_and_checks_budget
    ok = Struct.new(:success?).new(true)
    fail_status = Struct.new(:success?).new(false)
    encode = ->(values) { values.map { |v| "#{v.bytesize}:#{v}" }.join + "\n" }
    session_fields = LibTmux::Internal::Catalog.entity(:session).fields.values
    window_fields = LibTmux::Internal::Catalog.entity(:window).fields.values
    link_fields = LibTmux::Internal::Catalog.entity(:window_link).fields.values
    pane_fields = LibTmux::Internal::Catalog.entity(:pane).fields.values

    row_values = ->(fields, map) { fields.map { |f| map.fetch(f.name, (f.type == :integer || f.type == :boolean) ? "0" : "").to_s } }
    session_row = row_values.call(session_fields, {id: "$0", name: "main", window_count: "1"})
    window_row = row_values.call(window_fields, {id: "@0", name: "win", pane_count: "1"})
    link_row = row_values.call(link_fields, {session_id: "$0", window_id: "@0", index: "0", active: "1"})
    pane_row = row_values.call(pane_fields, {id: "%0", window_id: "@0", index: "0", active: "1", width: "80", height: "24"})

    cancel_after_filter = false
    cancelled = false
    token = Object.new
    token.define_singleton_method(:cancelled?) { cancelled }
    token.define_singleton_method(:reader) { nil }

    batch_calls = 0
    fake_server = Object.new
    fake_server.define_singleton_method(:run) do |argv, **_options|
      if argv.include?(";")
        batch_calls += 1
        stdout = (batch_calls == 1) ? "partial".b : "".b
        return LibTmux::CommandResult.new(stdout: stdout, stderr: "no current target\n".b,
          status: fail_status, elapsed_seconds: 0.01, pid: nil, argv: argv)
      end
      if argv.first == "list-sessions"
        LibTmux::CommandResult.new(stdout: encode.call(session_row).b, stderr: "".b,
          status: ok, elapsed_seconds: 0.01, pid: nil, argv: argv)
      elsif argv.first == "list-windows"
        LibTmux::CommandResult.new(stdout: encode.call(window_row + link_row).b, stderr: "".b,
          status: ok, elapsed_seconds: 0.01, pid: nil, argv: argv)
      elsif argv.first == "list-panes" && argv.include?("-f")
        cancelled = true if cancel_after_filter
        LibTmux::CommandResult.new(stdout: encode.call(["%0"]).b, stderr: "".b,
          status: ok, elapsed_seconds: 0.01, pid: nil, argv: argv)
      elsif argv.first == "list-panes"
        LibTmux::CommandResult.new(stdout: encode.call(pane_row).b, stderr: "".b,
          status: ok, elapsed_seconds: 0.01, pid: nil, argv: argv)
      else
        marker = argv.last.split('#{').first
        LibTmux::CommandResult.new(stdout: "".b, stderr: "unknown command: #{marker}3.4,100,200\n".b,
          status: fail_status, elapsed_seconds: 0.01, pid: nil, argv: argv)
      end
    end

    capture = LibTmux::Internal::Capture.new(fake_server, binding_key: "binding")
    snapshot, matched = capture.call_with_filter(pane_filter: "\#{==:\#{pane_active},1}")
    assert_equal 2, batch_calls
    assert_equal Set["%0"], matched
    filter_read = snapshot.reads.find { |entry| entry.fetch(:source) == :pane_filter }
    refute_nil filter_read
    assert_equal 2, filter_read.fetch(:attempt)
    assert_equal 1, filter_read.fetch(:rows)
    assert_operator filter_read.fetch(:bytes), :>, 0

    cancel_after_filter = true
    error = assert_raises(LibTmux::Cancelled) do
      capture.call_with_filter(pane_filter: "\#{==:\#{pane_active},1}", cancel: token)
    end
    assert_equal :observed, error.delivery
    assert_equal :capture, error.phase

    # Identity probe stderr bytes must stop fallback before list-sessions runs.
    seen = []
    probe_server = Object.new
    probe_server.define_singleton_method(:run) do |argv, **_options|
      if argv.include?(";")
        seen << :batched
        LibTmux::CommandResult.new(stdout: "".b, stderr: "no current target\n".b,
          status: fail_status, elapsed_seconds: 0.01, pid: nil, argv: argv)
      else
        seen << argv.first
        marker = argv.last.split('#{').first
        LibTmux::CommandResult.new(stdout: "".b, stderr: "unknown command: #{marker}3.4,100,200\n".b,
          status: fail_status, elapsed_seconds: 0.01, pid: nil, argv: argv)
      end
    end
    cap_error = assert_raises(LibTmux::CapacityError) do
      LibTmux::Internal::Capture.new(probe_server, binding_key: "binding").call(max_bytes: 20)
    end
    assert_equal :observed, cap_error.delivery
    assert_equal :capture, cap_error.phase
    assert_equal [:batched, "run-shel"], seen
  end

  private

  def build(rows, **options)
    assert defined?(LibTmux::Snapshot), "captured graph is not implemented"
    LibTmux::Snapshot.__send__(:new, rows: rows, binding_key: "binding", started_at: 1.0,
      finished_at: 2.0, reads: [], server_info: {}, **options)
  end

  def graph_rows
    {
      session: [{id: "$2", name: +"session", window_count: "3"}],
      window: [{id: "@10", name: "second", pane_count: "0"}, {id: "@2", name: "shared", pane_count: "2"}],
      pane: [
        {id: "%2", window_id: "@2", index: "4", title: "title", active: "1", dead_status: ""},
        {id: "%10", window_id: "@2", index: "0", title: "sibling", active: "0", dead_status: ""}
      ],
      window_link: [
        {session_id: "$2", window_id: "@10", index: "10", active: "0"},
        {session_id: "$2", window_id: "@2", index: "5", active: "0"},
        {session_id: "$2", window_id: "@2", index: "2", active: "1"}
      ]
    }
  end
end
