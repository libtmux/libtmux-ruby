# frozen_string_literal: true

require_relative "criteria"

module LibTmux
  module Internal
    # Compiles verified scalar pane predicates to tmux -f filters while keeping full-graph capture.
    class SourceQuery
      COLLECTIONS = {session: :sessions, window: :windows, pane: :panes,
                     window_link: :window_links, client: :clients}.freeze
      DIALECT = "tmux-filter-v1"
      MAX_FILTER_BYTES = 4096
      MAX_COMPILE_DEPTH = 16
      NUMERIC_OPS = {lt: "e|<", lte: "e|<=", gt: "e|>", gte: "e|>="}.freeze
      UNSAFE_LITERAL = /[{\}\r\n\0]/
      private_constant :COLLECTIONS, :DIALECT, :MAX_FILTER_BYTES, :MAX_COMPILE_DEPTH, :NUMERIC_OPS, :UNSAFE_LITERAL

      def initialize(entity, where:, pushdown: :auto)
        unless %i[auto never required].include?(pushdown)
          raise ArgumentError, "pushdown must be :auto, :never or :required"
        end
        @expression = FilterExpr.build(entity, where)
        @entity = entity
        @collection = COLLECTIONS.fetch(entity)
        @pushdown = pushdown
        @pushed_filter, @residual_expr, reasons = plan(entity, pushdown)
        pushed = @pushed_filter ? {"dialect" => DIALECT, "format" => @pushed_filter} : nil
        residual = @residual_expr&.to_h
        executable = pushdown != :required || (!@pushed_filter.nil? && @residual_expr.nil?)
        @explanation = freeze_tree({entity: entity, requested_pushdown: pushdown,
          capture: :full_graph, capture_requirements: %i[session window window_link pane] + (entity == :client ? [:client] : []),
          pushed: pushed, residual: residual, executable: executable,
          rejected_optimization_reasons: reasons})
        freeze
      end

      def explain
        @explanation
      end

      def inspect
        "#<#{self.class} entity=#{@entity} capture=full_graph pushdown=#{@pushdown} pushed=#{!@pushed_filter.nil?}>"
      end

      def execute(server, **options)
        if options.key?(:pane_filter)
          raise ArgumentError, "unknown keyword: :pane_filter"
        end
        if @pushdown == :required && !@explanation.fetch(:executable)
          raise UnsupportedFeatureError.new("required pushdown could not compile the full predicate; use :auto or :never", phase: :plan)
        end
        options = options.merge(clients: true) if @entity == :client
        if @pushed_filter && server.respond_to?(:snapshot_with_filter, true)
          snapshot, matched_ids = server.__send__(:snapshot_with_filter, pane_filter: @pushed_filter, **options)
          panes = snapshot.panes
          @expression.__send__(:preflight, panes.to_a)
          filtered = panes.select { |pane| matched_ids.include?(pane.id) }
          return @residual_expr ? filtered.where(@residual_expr) : filtered
        end
        server.snapshot(**options).public_send(@collection).where(@expression)
      end

      private

      def plan(entity, pushdown)
        return [nil, @expression, []] if pushdown == :never
        unless entity == :pane
          return [nil, @expression, ["tmux -f pushdown is only implemented for pane queries"]]
        end
        tree = @expression.instance_variable_get(:@tree)
        if tree.empty?
          return [nil, @expression, ["empty predicate has nothing to push down"]]
        end
        pushed, residual = compile_tree(Catalog.entity(entity), tree, 0)
        if pushed && pushed.bytesize > MAX_FILTER_BYTES
          return [nil, @expression, ["compiled tmux filter exceeds byte limit"]]
        end
        reasons = if pushed.nil?
          ["predicate could not be compiled to a tmux -f filter"]
        elsif residual
          ["residual predicate could not be compiled to a tmux -f filter"]
        else
          []
        end
        residual_expr = residual ? FilterExpr.__send__(:new, entity, freeze_tree(residual)) : nil
        [pushed, residual_expr, reasons]
      end

      def compile_tree(schema, tree, depth)
        return [nil, tree] if depth > MAX_COMPILE_DEPTH || tree.empty?

        pushed_parts = []
        residual_parts = {}
        tree.each do |name, condition|
          part_pushed, part_residual = compile_entry(schema, name, condition, depth)
          pushed_parts << part_pushed if part_pushed
          residual_parts[name] = part_residual if part_residual
        end
        [join_binary("&&", pushed_parts), residual_parts.empty? ? nil : residual_parts]
      end

      def compile_entry(schema, name, condition, depth)
        case name
        when :and
          compile_and(schema, condition, depth + 1)
        when :or
          compile_or(schema, condition, depth + 1)
        when :not
          child_pushed, child_residual = compile_tree(schema, condition, depth + 1)
          if child_pushed && child_residual.nil?
            ["\#{==:#{child_pushed},0}", nil]
          else
            [nil, condition]
          end
        else
          field = schema.fields[name]
          return [nil, condition] unless field

          compile_scalar(field, condition, depth + 1)
        end
      end

      def compile_and(schema, children, depth)
        return [nil, children] if depth > MAX_COMPILE_DEPTH || children.empty?

        pushed_parts = []
        residual_parts = []
        children.each do |child|
          child_pushed, child_residual = compile_tree(schema, child, depth + 1)
          pushed_parts << child_pushed if child_pushed
          residual_parts << child_residual if child_residual
        end
        [join_binary("&&", pushed_parts), residual_parts.empty? ? nil : residual_parts]
      end

      def compile_or(schema, children, depth)
        return [nil, children] if depth > MAX_COMPILE_DEPTH || children.empty?

        pushed_parts = []
        children.each do |child|
          child_pushed, child_residual = compile_tree(schema, child, depth + 1)
          return [nil, children] unless child_pushed && child_residual.nil?

          pushed_parts << child_pushed
        end
        [join_binary("||", pushed_parts), nil]
      end

      def compile_scalar(field, condition, depth)
        return [nil, condition] if depth > MAX_COMPILE_DEPTH

        pushed_parts = []
        residual_parts = {}
        condition.each do |op, value|
          part = compile_operator(field, op, value, depth)
          if part
            pushed_parts << part
          else
            residual_parts[op] = value
          end
        end
        [join_binary("&&", pushed_parts), residual_parts.empty? ? nil : residual_parts]
      end

      def compile_operator(field, op, value, depth)
        return nil if depth > MAX_COMPILE_DEPTH

        fmt = "\#{#{field.format}}"
        case op
        when :equals
          compile_equals(field, fmt, value)
        when :not
          inner_pushed, inner_residual = compile_scalar(field, value, depth + 1)
          inner_pushed && inner_residual.nil? ? "\#{==:#{inner_pushed},0}" : nil
        when :in
          compile_in(field, fmt, value)
        when :lt, :lte, :gt, :gte
          return nil unless field.type == :integer

          comparison = "\#{#{NUMERIC_OPS.fetch(op)}:#{fmt},#{value}}"
          field.empty_is_null ? "\#{&&:\#{!=:#{fmt},},#{comparison}}" : comparison
        else
          nil
        end
      end

      def compile_equals(field, fmt, value)
        return "\#{==:#{fmt},}" if value.nil? && field.empty_is_null
        return nil if value.nil?

        case field.type
        when :boolean
          "\#{==:#{fmt},#{value ? 1 : 0}}"
        when :integer
          "\#{==:#{fmt},#{value}}"
        when :text, :string, :id
          return nil if field.empty_is_null && value.empty?

          escaped = escape_literal(value)
          escaped ? "\#{==:#{fmt},#{escaped}}" : nil
        end
      end

      def compile_in(field, fmt, values)
        return nil if values.empty?

        parts = values.map { |item| compile_equals(field, fmt, item) }
        return nil if parts.any?(&:nil?)

        join_binary("||", parts)
      end

      def escape_literal(value)
        return nil unless value.is_a?(String)
        return nil if UNSAFE_LITERAL.match?(value)

        value.gsub("#", "##").gsub(",", "#,")
      end

      def join_binary(operator, parts)
        return nil if parts.empty?

        parts.reduce { |left, right| "\#{#{operator}:#{left},#{right}}" }
      end

      def freeze_tree(value)
        case value
        when Hash then value.to_h { |key, child| [key, freeze_tree(child)] }.freeze
        when Array then value.map { |child| freeze_tree(child) }.freeze
        when String then value.dup.freeze
        else value
        end
      end
    end
  end
end
