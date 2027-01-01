# frozen_string_literal: true

require "libtmux/errors"
require "libtmux/metadata"
require "libtmux/capabilities"

module LibTmux
  module Internal
    # Internal collaborator for Server-backed helpers shared across handles,
    # options, capture, program, and extension gems without expanding Server's
    # public API.
    module ServerOps
      # One line of show-environment -s. A quoted value can span lines.
      ENVIRONMENT_RECORD = /\G(?:unset ([^\n]*);|([^=]*)="((?:[^"\\]|\\.)*)"; export \2;)\n/mn
      private_constant :ENVIRONMENT_RECORD

      class OperationBudget
        def initialize(timeout, cancel, clock)
          raise ArgumentError, "timeout must be finite" unless timeout.is_a?(Numeric) && timeout.finite?
          if cancel && (!cancel.respond_to?(:reader) || !cancel.respond_to?(:cancelled?))
            raise ArgumentError, "cancel must provide a cancellation reader and state"
          end
          @clock, @cancel = clock, cancel
          @deadline = clock.call + timeout
          @dispatched = false
        end

        def options
          delivery = @dispatched ? :possibly_sent : :not_sent
          raise Cancelled.new("operation was cancelled", phase: :admission, delivery: delivery) if @cancel&.cancelled?

          remaining = @deadline - @clock.call
          unless remaining.positive?
            raise DeadlineExceeded.new("operation deadline elapsed", phase: :admission, delivery: delivery)
          end
          @dispatched = true
          {timeout: remaining, cancel: @cancel}
        end

        def expired? = @clock.call >= @deadline
      end

      module_function

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def operation_budget(timeout, cancel, clock = method(:monotonic))
        OperationBudget.new(timeout, cancel, clock)
      end

      def server_budget(server, timeout, cancel)
        clock = server.respond_to?(:monotonic, true) ? -> { server.__send__(:monotonic) } : method(:monotonic)
        OperationBudget.new(timeout, cancel, clock)
      end

      def reject_block!(method_name, block)
        raise ArgumentError, "#{method_name} does not accept a block" if block
      end

      def validate_argv(argv)
        unless argv.is_a?(Array) && !argv.empty? && argv.all? { |value| value.is_a?(String) && !value.include?("\0") }
          raise ArgumentError, "argv must be a nonempty Array of Strings without NUL"
        end
      end

      def encode_arguments(arguments)
        validate_argv(arguments)
        # cmd_parse_from_arguments consumes one backslash before a final ';'.
        arguments.map { |value| value.end_with?(";") ? "#{value[0...-1]}\\;" : value }
      end

      def check_command_result(command, result)
        unless result.success?
          message = "tmux #{command} failed"
          line = result.stderr.byteslice(0, 240).partition(/[\r\n]/).first
          reason = line.force_encoding(Encoding::UTF_8).scrub("?").gsub(/[[:cntrl:]\p{Cf}\p{Zl}\p{Zp}]/, "?")
          message += reason.empty? ? " and gave no reason, which a failing hook can cause" : ": #{reason}"
          raise CommandError.new(message, result: result, phase: :command)
        end

        result
      end

      def execute_typed(server, arguments, repaired_break: false, stdout_tail: nil, **options)
        arguments = encode_arguments(arguments)
        result = if repaired_break || stdout_tail
          server.__send__(:dispatch, arguments, repaired_break: repaired_break, stdout_tail: stdout_tail, **options)
        else
          server.run(arguments, **options)
        end
        check_command_result(arguments.first, result)
      end

      # Runs a command that only prints. When it fails without a message, only a
      # user's hook failed, and tmux had printed the reply.
      def execute_query(server, arguments, **options)
        execute_typed(server, arguments, **options)
      rescue CommandError => error
        raise unless error.result.status.exited? && error.result.stderr.empty?
        error.result
      end

      def tmux_command(arguments)
        validate_argv(arguments)
        arguments.map { |argument| "'#{argument.gsub("'") { "'\\''" }}'" }.join(" ")
      end

      def metadata_format(fields)
        Metadata.format(fields)
      end

      def id_format(kind)
        "\#{n:#{kind}_id}:\#{#{kind}_id}"
      end

      def decode_integer(value, label)
        unless value.match?(/\A\d+\z/)
          raise FieldDecodeError.new("#{label} is malformed", phase: :decode, delivery: :observed)
        end
        Integer(value, 10)
      end

      def environment_name(name)
        unless name.is_a?(String) && name.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
          raise ArgumentError, "environment name must be a portable variable name"
        end
        name
      end

      def pane_command(command)
        validate_argv(command)
        raise ArgumentError, "command executable must not be empty" if command.first.empty?

        # A single tmux argument would invoke $SHELL -c instead of execvp.
        (command.length == 1) ? ["/usr/bin/env", "--", *command] : command
      end

      def creation_command(command)
        command.nil? ? [] : ["--", *pane_command(command)]
      end

      def creation_options(cwd:, environment:)
        arguments = []
        if cwd
          unless cwd.is_a?(String) && !cwd.empty? && !cwd.include?("\0")
            raise ArgumentError, "cwd must be a nonempty String without NUL"
          end
          directory = File.expand_path(cwd)
          unless File.directory?(directory) && File.executable?(directory)
            raise ArgumentError, "cwd must name an existing accessible directory"
          end

          # tmux expands -c as a format, while -e values are literal.
          arguments.concat(["-c", directory.gsub("#", "##")])
        end
        raise ArgumentError, "environment must be a Hash" unless environment.is_a?(Hash)

        environment.each do |name, value|
          environment_name(name)
          unless value.is_a?(String) && !value.include?("\0")
            raise ArgumentError, "environment values must be Strings without NUL"
          end
          arguments.concat(["-e", "#{name}=#{value}"])
        end
        arguments
      end

      def literal_name(name, release)
        unless name.is_a?(String) && !name.empty? && !name.include?("\0")
          raise ArgumentError, "name must be a nonempty String without NUL"
        end
        # Exact tmux 3.7 rejects these in session and window names, so the
        # refusal comes before any effect.
        if Capabilities.workaround("name-separators-rejected").applies?(release) && name.match?(/[:.]/)
          raise UnsupportedFeatureError.new("tmux 3.7 rejects ':' and '.' in session and window names",
            phase: :admission, delivery: :not_sent)
        end
        name.gsub("#", "##")
      end

      def require_command_flag(server, command, flag, budget:)
        result = execute_typed(server, ["list-commands", "-F", metadata_format(%w[command_list_name command_list_usage]), command], **budget.options)
        commands = Metadata.decode(result.stdout, fields: 2, quoted: true).to_h
        usage = commands.fetch(command) do
          raise UnsupportedFeatureError.new("tmux does not advertise #{command}", phase: :admission)
        end
        unless usage.scan(/\[-([A-Za-z]+)(?:\]|\s)/).flatten.any? { |flags| flags.include?(flag) }
          raise UnsupportedFeatureError.new("tmux does not advertise #{command} -#{flag}", phase: :admission)
        end
      end

      def mutate_environment(server, flags, name, value, hidden:, timeout: 5.0, cancel: nil)
        execute_typed(server, ["set-environment", *flags, *(hidden ? ["-h"] : []), "--", environment_name(name), value],
          timeout: timeout, cancel: cancel)
      end

      def read_environment(server, flags, name, hidden:, timeout: 5.0, cancel: nil)
        name = environment_name(name)
        result = execute_typed(server, ["show-environment", "-s", *flags, *(hidden ? ["-h"] : []), "--", name],
          timeout: timeout, cancel: cancel)
        return nil if result.stdout == "unset #{name};\n"

        prefix, suffix = "#{name}=\"", "\"; export #{name};\n"
        unless result.stdout.start_with?(prefix) && result.stdout.end_with?(suffix)
          raise ProtocolError.new("tmux returned an unexpected environment record", phase: :decode, delivery: :observed)
        end

        Metadata.unquote(result.stdout.byteslice(prefix.bytesize, result.stdout.bytesize - prefix.bytesize - suffix.bytesize)).freeze
      end

      # Maps each listed name to its value, or to nil where a pane loses it. Text
      # that a user's hook prints follows the records.
      def list_environment(server, flags, **options)
        output = execute_query(server, ["show-environment", "-s", *flags], **options).stdout.b
        variables, offset = {}, 0
        while (record = ENVIRONMENT_RECORD.match(output, offset))
          variables[record[1] || record[2]] = record[3] && Metadata.unquote(record[3])
          offset = record.end(0)
        end
        variables
      end

      # Delegates only the private binding/release checks owned by Server.
      def target(server, ref, kind)
        server.__send__(:target, ref, kind)
      end

      def tmux_release(server)
        server.__send__(:tmux_release)
      end

      def build_entity(server, kind, id)
        server.__send__(:build_entity, kind, id)
      end

      def list_entities(server, kind, options, global: false, timeout: 5.0, cancel: nil)
        server.__send__(:list_entities, kind, options, global: global, timeout: timeout, cancel: cancel)
      end

      def acquire_links(server, flags, timeout: 5.0, cancel: nil)
        server.__send__(:acquire_links, flags, timeout: timeout, cancel: cancel)
      end

      def execute_link(server, refs, command, arguments, timeout: 5.0, cancel: nil, budget: nil)
        server.__send__(:execute_link, refs, command, arguments, timeout: timeout, cancel: cancel, budget: budget)
      end

      def builtin_spellings(server, *commands, budget:)
        server.__send__(:builtin_spellings, *commands, budget: budget)
      end

      def kill_session_with_windows(server, ref, expected, expected_panes, timeout:, cancel:)
        server.__send__(:kill_session_with_windows, ref, expected, expected_panes, timeout: timeout, cancel: cancel)
      end

      def split_window(server, ref, **options)
        server.__send__(:split_window, ref, **options)
      end

      def create_window(server, ref, **options)
        server.__send__(:create_window, ref, **options)
      end

      def with_bound_endpoint(server, &block)
        server.__send__(:with_bound_endpoint, &block)
      end
    end
  end
end
