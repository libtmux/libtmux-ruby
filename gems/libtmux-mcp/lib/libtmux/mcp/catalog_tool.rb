# frozen_string_literal: true

require "json_schemer"

module LibTmux
  module MCP
    # Handshake metadata does not need schemas. Validate each through the SDK
    # before exposing it; Application validates both before dispatching effects.
    class CatalogTool < ::MCP::Tool
      class << self
        def define(input_schema:, output_schema:, **metadata, &block)
          super(**metadata, &block).tap do |tool|
            tool.instance_variable_set(:@input_definition, input_schema)
            tool.instance_variable_set(:@output_definition, output_schema)
          end
        end

        def input_schema_value
          @input_schema_value ||= ::MCP::Tool::InputSchema.new(@input_definition)
        end

        def output_schema_value
          @output_schema_value ||= ::MCP::Tool::OutputSchema.new(@output_definition)
        end

        def invalid_arguments_message(arguments)
          fallback = "Arguments do not match the operation schema."
          return fallback unless name_value == "tmux_snapshot"
          return "Arguments must be a JSON object." unless arguments.is_a?(Hash)

          fields = @input_definition.fetch("properties").keys
          unless (arguments.keys - fields).empty?
            return "Unexpected property. Use #{fields.join(", ")}."
          end
          unless arguments.key?("entity") || arguments.key?("cursor")
            return "Provide entity or cursor."
          end
          if arguments.key?("cursor") && arguments.size > 1
            return "Provide cursor alone to continue a capture."
          end

          @input_diagnostics ||= JSONSchemer.schema(@input_definition, format: false)
          issue = @input_diagnostics.validate(arguments).first
          return fallback unless issue

          pointer = issue.fetch("data_pointer")
          field = pointer.split("/", 3)[1]
          return fallback unless fields.include?(field)

          declared_path = issue.fetch("schema_pointer").scan(%r{/properties(/[^/]+)}).flatten.join
          return "/#{field} must match the advertised schema." unless pointer == declared_path

          schema = issue.fetch("schema")
          case issue.fetch("type")
          when "enum"
            "#{pointer} must be one of #{schema.fetch("enum").join(", ")}."
          when "minimum"
            "#{pointer} must be at least #{schema.fetch("minimum")}."
          when "maximum"
            "#{pointer} must be at most #{schema.fetch("maximum")}."
          else
            if issue["x-error"] || issue["i18n"]
              "#{pointer} must match the advertised schema."
            else
              issue.fetch("error")
            end
          end
        end

        def to_h
          input_schema_value
          output_schema_value
          super
        end
      end
    end
    private_constant :CatalogTool
  end
end
