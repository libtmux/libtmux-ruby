# frozen_string_literal: true

require "securerandom"
require_relative "snapshot"
require_relative "metadata"
require_relative "process"
require_relative "server_ops"
require_relative "tmux_version"

module LibTmux
  module Internal
    class Capture
      NO_CURRENT_TARGET = "no current target\n".b.freeze
      private_constant :NO_CURRENT_TARGET

      def initialize(server, binding_key:)
        @server = server
        @binding_key = binding_key.dup.freeze
      end

      def call(timeout: 5.0, cancel: nil, clients: false, max_bytes: 1 << 20,
        max_rows: 10_000, max_field_bytes: 1 << 16)
        call_with_filter(timeout: timeout, cancel: cancel, clients: clients,
          max_bytes: max_bytes, max_rows: max_rows, max_field_bytes: max_field_bytes,
          pane_filter: nil).first
      end

      def call_with_filter(timeout: 5.0, cancel: nil, clients: false, max_bytes: 1 << 20,
        max_rows: 10_000, max_field_bytes: 1 << 16, pane_filter: nil)
        validate_options(timeout, cancel, clients, max_bytes, max_rows, max_field_bytes, pane_filter)
        started_at = monotonic
        budget = {deadline: started_at + timeout, cancel: cancel, max_bytes: max_bytes,
                  max_rows: max_rows, max_field_bytes: max_field_bytes, bytes: 0, rows: 0, reads: [], observed: false}
        2.times do |attempt|
          rows, matched_ids, server_info = acquire_batched(budget, attempt + 1, clients, pane_filter)
          check_budget(budget)
          verify_matched_ids(rows, matched_ids) if pane_filter
          snapshot = Snapshot.__send__(:new, rows: rows, binding_key: @binding_key,
            started_at: started_at, finished_at: monotonic, reads: budget.fetch(:reads), server_info: server_info)
          check_budget(budget)
          return [snapshot, matched_ids]
        rescue InconsistentSnapshotError
          raise if attempt == 1
          check_budget(budget)
        end
      end

      private

      def validate_options(timeout, cancel, clients, max_bytes, max_rows, max_field_bytes, pane_filter)
        unless timeout.is_a?(Numeric) && timeout.finite?
          raise ArgumentError, "capture timeout must be finite"
        end
        unless [max_bytes, max_rows, max_field_bytes].all? { |value| value.is_a?(Integer) && value.positive? }
          raise ArgumentError, "capture limits must be positive integers"
        end
        unless clients == true || clients == false
          raise ArgumentError, "clients must be a Boolean"
        end
        if cancel && !(cancel.respond_to?(:cancelled?) && cancel.respond_to?(:reader))
          raise ArgumentError, "cancel must be a cancellation token"
        end
        if !(pane_filter.nil? || (pane_filter.is_a?(String) && !pane_filter.empty?))
          raise ArgumentError, "pane_filter must be a nonempty String or nil"
        end
      end

      def acquire_batched(budget, attempt, clients, pane_filter)
        started_at = monotonic
        remaining = check_budget(budget)
        nonce = SecureRandom.hex(16)
        schemas = catalog_fields
        argv, marker = build_batched_argv(nonce, schemas, clients, pane_filter)
        result = @server.run(argv, timeout: remaining, cancel: budget.fetch(:cancel))
        finished_at = monotonic
        budget[:observed] = true
        if result.stderr.b == NO_CURRENT_TARGET
          return acquire_empty_or_fallback(budget, attempt, clients, pane_filter) if result.stdout.empty?

          budget[:bytes] += result.stderr.bytesize + result.stdout.bytesize
          capacity("capture exceeds its total byte limit") if budget.fetch(:bytes) > budget.fetch(:max_bytes)
          raise InconsistentSnapshotError.new("tmux lost current target mid-capture",
            delivery: :observed, phase: :capture)
        end

        server_info = parse_batched_server_info(result, marker)
        budget[:bytes] += result.stderr.bytesize + result.stdout.bytesize
        capacity("capture exceeds its total byte limit") if budget.fetch(:bytes) > budget.fetch(:max_bytes)
        budget[:rows] += 1
        budget.fetch(:reads) << {source: :server, attempt: attempt, started_at: started_at,
                                finished_at: finished_at, bytes: result.stderr.bytesize, rows: 1}
        decoded, section_bytes = demux_and_decode(result.stdout, nonce, schemas, budget,
          clients: clients, filtered: !pane_filter.nil?)
        build_batched_result(budget, attempt, started_at, finished_at, schemas, decoded, section_bytes,
          clients: clients, filtered: !pane_filter.nil?, server_info: server_info)
      end

      def catalog_fields
        {
          session: Catalog.entity(:session).fields.values,
          window: Catalog.entity(:window).fields.values,
          window_link: Catalog.entity(:window_link).fields.values,
          pane: Catalog.entity(:pane).fields.values,
          client: Catalog.entity(:client).fields.values
        }
      end

      def build_batched_argv(nonce, schemas, clients, pane_filter)
        window_link_formats = (schemas.fetch(:window) + schemas.fetch(:window_link)).map(&:format)
        argv = [
          "list-sessions", "-F", "#{nonce}S#{framing(schemas.fetch(:session).map(&:format))}", ";",
          "list-windows", "-a", "-F", "#{nonce}W#{framing(window_link_formats)}", ";",
          "list-panes", "-a", "-F", "#{nonce}P#{framing(schemas.fetch(:pane).map(&:format))}", ";"
        ]
        if clients
          argv.concat(["list-clients", "-F", "#{nonce}C#{framing(schemas.fetch(:client).map(&:format))}", ";"])
        end
        if pane_filter
          encoded_filter = pane_filter.end_with?(";") ? "#{pane_filter[0...-1]}\\;" : pane_filter
          argv.concat(["list-panes", "-a", "-f", encoded_filter, "-F", "#{nonce}M#{framing(["pane_id"])}", ";"])
        end
        identity_argv, marker = TmuxVersion.daemon_identity_argv
        [argv + identity_argv, marker]
      end

      def parse_batched_server_info(result, marker)
        synthetic = CommandResult.new(stdout: "".b, stderr: result.stderr, status: result.status,
          elapsed_seconds: result.elapsed_seconds, pid: result.pid, argv: result.argv)
        identity = TmuxVersion.parse_daemon_identity(synthetic, marker, phase: :capture)
        verify_supported_version(identity)
      end

      def verify_supported_version(identity)
        TmuxVersion.require_supported(identity.fetch(:version))
        identity.merge(capabilities: {metadata: :byte_counted, field_baseline: TmuxVersion::MINIMUM})
      rescue UnsupportedFeatureError => error
        raise UnsupportedFeatureError.new(error.message, delivery: :observed, phase: :capture)
      end

      def demux_and_decode(stdout, nonce, schemas, budget, clients:, filtered:)
        field_counts = {
          "S" => schemas.fetch(:session).length,
          "W" => schemas.fetch(:window).length + schemas.fetch(:window_link).length,
          "P" => schemas.fetch(:pane).length
        }
        field_counts["C"] = schemas.fetch(:client).length if clients
        field_counts["M"] = 1 if filtered
        decoded = field_counts.keys.to_h { |tag| [tag, []] }
        section_bytes = field_counts.keys.to_h { |tag| [tag, 0] }
        bytes = Metadata.unquote(stdout)
        prefix = nonce.b
        prefix_bytes = prefix.bytesize
        offset = 0
        while offset < bytes.bytesize
          unless bytes.byteslice(offset, prefix_bytes) == prefix && offset + prefix_bytes < bytes.bytesize
            raise ProtocolError.new("invalid batched capture framing", delivery: :observed, phase: :decode)
          end
          tag = bytes.getbyte(offset + prefix_bytes)&.chr(Encoding::BINARY)
          field_count = field_counts[tag]
          unless field_count
            raise ProtocolError.new("unexpected batched capture section tag", delivery: :observed, phase: :decode)
          end
          if tag != "M"
            capacity("capture exceeds its total row limit") if budget.fetch(:rows) >= budget.fetch(:max_rows)
          elsif decoded.fetch("M").length >= budget.fetch(:max_rows)
            capacity("capture exceeds its total row limit")
          end
          row_start = offset + prefix_bytes + 1
          row, offset = Metadata.decode_row(bytes, row_start, fields: field_count,
            max_field_bytes: budget.fetch(:max_field_bytes))
          decoded.fetch(tag) << row
          section_bytes[tag] += offset - row_start
          budget[:rows] += 1 if tag != "M"
        end
        [decoded, section_bytes]
      end

      def build_batched_result(budget, attempt, started_at, finished_at, schemas, decoded, section_bytes,
        clients:, filtered:, server_info:)
        record_section = lambda do |source, tag|
          rows = decoded.fetch(tag)
          budget.fetch(:reads) << {source: source, attempt: attempt, started_at: started_at,
                                  finished_at: finished_at, bytes: section_bytes.fetch(tag), rows: rows.length}
          rows
        end
        sessions = record_section.call(:session, "S").map { |row| zip_fields(schemas.fetch(:session), row) }
        window_fields = schemas.fetch(:window)
        link_fields = schemas.fetch(:window_link)
        combined = record_section.call(:window_link, "W")
        windows = []
        links = []
        combined.each do |row|
          windows << zip_fields(window_fields, row.take(window_fields.length))
          links << zip_fields(link_fields, row.drop(window_fields.length))
        end
        panes = record_section.call(:pane, "P").map { |row| zip_fields(schemas.fetch(:pane), row) }
        rows = {session: sessions, window: windows, window_link: links, pane: panes}
        if clients
          rows[:client] = record_section.call(:client, "C").map { |row| zip_fields(schemas.fetch(:client), row) }
        end
        matched_ids = if filtered
          decoded.fetch("M").map { |row| row.fetch(0).dup.force_encoding(Encoding::UTF_8).freeze }.to_set.freeze
        end
        [rows, matched_ids, server_info]
      end

      def decode_matched_ids(bytes, budget)
        rows = Metadata.decode(bytes, fields: 1, quoted: true, max_bytes: budget.fetch(:max_bytes),
          max_rows: budget.fetch(:max_rows), max_field_bytes: budget.fetch(:max_field_bytes))
        rows.map { |row| row.fetch(0).dup.force_encoding(Encoding::UTF_8).freeze }.to_set.freeze
      end

      def zip_fields(fields, row)
        fields.map(&:name).zip(row).to_h
      end

      def verify_matched_ids(rows, matched_ids)
        pane_ids = rows.fetch(:pane).map { |pane| pane.fetch(:id).dup.force_encoding(Encoding::UTF_8) }.to_set
        return if matched_ids.subset?(pane_ids)

        raise InconsistentSnapshotError.new("filtered pane result did not match captured panes",
          delivery: :observed, phase: :capture)
      end

      def acquire_empty_or_fallback(budget, attempt, clients, pane_filter)
        server_info = acquire_server_info(budget, attempt)
        sessions = catalog_read(budget, :session, attempt, ["list-sessions"])
        if sessions.empty?
          # tmux has no windows or panes without a session. Their list commands
          # nevertheless require a default target, so the complete empty root
          # supplies this evidence without treating command failures as emptiness.
          rows = {session: sessions, window: [], window_link: [], pane: []}
          rows[:client] = [] if clients
          return [rows, pane_filter ? Set.new.freeze : nil, server_info]
        end
        rows = acquire_rows_after_sessions(budget, attempt, clients, sessions)
        matched_ids = pane_filter ? acquire_filtered_ids(budget, attempt, pane_filter) : nil
        [rows, matched_ids, server_info]
      end

      def acquire_server_info(budget, attempt)
        identity = read_identity(budget, attempt)
        verify_supported_version(identity)
      end

      # The identity travels in the probe's error text so that no user hook fires.
      def read_identity(budget, attempt)
        started_at = monotonic
        remaining = check_budget(budget)
        argv, marker = TmuxVersion.daemon_identity_argv
        result = @server.run(argv, timeout: remaining, cancel: budget.fetch(:cancel))
        identity = TmuxVersion.parse_daemon_identity(result, marker, phase: :capture)
        budget[:bytes] += result.stderr.bytesize
        capacity("capture exceeds its total byte limit") if budget.fetch(:bytes) > budget.fetch(:max_bytes)
        budget[:rows] += 1
        budget.fetch(:reads) << {source: :server, attempt: attempt, started_at: started_at, finished_at: monotonic,
                                bytes: result.stderr.bytesize, rows: 1}
        identity
      end

      def acquire_rows_after_sessions(budget, attempt, clients, sessions)
        window_fields = Catalog.entity(:window).fields.values
        link_fields = Catalog.entity(:window_link).fields.values
        combined = read(budget, :window_link, attempt,
          ["list-windows", "-a", "-F", framing((window_fields + link_fields).map(&:format))],
          window_fields.length + link_fields.length)
        windows = []
        links = []
        combined.each do |row|
          windows << zip_fields(window_fields, row.take(window_fields.length))
          links << zip_fields(link_fields, row.drop(window_fields.length))
        end
        rows = {session: sessions, window: windows, window_link: links,
                pane: catalog_read(budget, :pane, attempt, ["list-panes", "-a"])}
        rows[:client] = catalog_read(budget, :client, attempt, ["list-clients"]) if clients
        rows
      end

      def acquire_filtered_ids(budget, attempt, pane_filter)
        started_at = monotonic
        remaining = check_budget(budget)
        result = ServerOps.execute_typed(@server, ["list-panes", "-a", "-f", pane_filter, "-F", framing(["pane_id"])],
          timeout: remaining, cancel: budget.fetch(:cancel))
        finished_at = monotonic
        budget[:bytes] += result.stdout.bytesize
        capacity("capture exceeds its total byte limit") if budget.fetch(:bytes) > budget.fetch(:max_bytes)
        matched = decode_matched_ids(result.stdout, budget)
        budget.fetch(:reads) << {source: :pane_filter, attempt: attempt, started_at: started_at,
                                finished_at: finished_at, bytes: result.stdout.bytesize, rows: matched.size}
        check_budget(budget)
        matched
      end

      def catalog_read(budget, kind, attempt, command)
        fields = Catalog.entity(kind).fields.values
        read(budget, kind, attempt, command + ["-F", framing(fields.map(&:format))], fields.length)
          .map { |row| zip_fields(fields, row) }
      end

      def framing(formats)
        Metadata.format(formats)
      end

      def read(budget, source, attempt, argv, field_count)
        started_at = monotonic
        remaining = check_budget(budget)
        result = ServerOps.execute_typed(@server, argv, timeout: remaining, cancel: budget.fetch(:cancel))
        finished_at = monotonic
        budget[:bytes] += result.stdout.bytesize
        capacity("capture exceeds its total byte limit") if budget.fetch(:bytes) > budget.fetch(:max_bytes)
        remaining_rows = budget.fetch(:max_rows) - budget.fetch(:rows)
        capacity("capture exceeds its total row limit") if remaining_rows <= 0 && !result.stdout.empty?
        rows = Metadata.decode(result.stdout, fields: field_count, quoted: true, max_bytes: budget.fetch(:max_bytes),
          max_rows: [remaining_rows, 1].max, max_field_bytes: budget.fetch(:max_field_bytes))
        budget[:rows] += rows.length
        budget.fetch(:reads) << {source: source, attempt: attempt, started_at: started_at,
                                finished_at: finished_at, bytes: result.stdout.bytesize, rows: rows.length}
        rows
      end

      def check_budget(budget)
        delivery = (budget.fetch(:observed) || !budget.fetch(:reads).empty?) ? :observed : :not_sent
        if budget.fetch(:cancel)&.cancelled?
          raise Cancelled.new("capture cancelled", delivery: delivery, phase: :capture)
        end
        remaining = budget.fetch(:deadline) - monotonic
        unless remaining.positive?
          raise DeadlineExceeded.new("capture exceeded its deadline", delivery: delivery, phase: :capture)
        end
        remaining
      end

      def capacity(message)
        raise CapacityError.new(message, delivery: :observed, phase: :capture)
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
