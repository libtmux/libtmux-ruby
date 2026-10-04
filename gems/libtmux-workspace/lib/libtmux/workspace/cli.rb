# frozen_string_literal: true

require "libtmux/workspace"
require "optparse"
require "fcntl"

module LibTmux
  class Workspace
    class CLI
      def self.run(arguments, out: $stdout, err: $stderr, directory: Dir.pwd, environment: ENV)
        new(arguments, out, err, directory, environment).run
      end

      def initialize(arguments, out, err, directory, environment)
        @arguments, @out, @err, @directory, @environment =
          arguments.dup,
          out,
          err,
          directory,
          environment
        @json = @arguments.include?("--json")
        @options = { timeout: 5.0, environment: {}, expand_environment: false, compensate: false }
      end
      private_class_method :new

      def run
        return help if @arguments == ["--help"] || @arguments == ["-h"]
        return version if @arguments == ["--version"]

        command = @arguments.shift
        raise ArgumentError unless %w[validate plan load attach].include?(command)

        @arguments
          .take_while { |argument| argument != "--" }
          .each_with_index do |argument, index|
            next unless argument == "--switch"
            value = @arguments[index + 1]
            raise OptionParser::MissingArgument, "--switch" if !value || value.start_with?("-")
          end
        parser.parse!(@arguments)
        return help if @options[:help]
        return version if @options[:version]

        return attach_existing if command == "attach"

        validate_arguments(command)
        term = attachment_term if @options[:attach]
        file = configuration_file
        workspace =
          Workspace.load(
            file,
            expand_environment: @options.fetch(:expand_environment),
            environment: @options.fetch(:environment)
          )
        case command
        when "validate"
          emit(
            { "valid" => true, "profile" => PROFILE, "version" => CONFIG_VERSION },
            "Workspace configuration is valid."
          )
        when "plan"
          if @options[:live]
            plan =
              with_server do |server|
                workspace.plan(snapshot: server.snapshot(timeout: @options.fetch(:timeout)))
              end
            emit(plan.to_h, human_plan(plan))
          else
            plan = workspace.plan
            emit(plan.to_h, human_plan(plan))
          end
        when "load"
          with_server do |server|
            @result =
              workspace.plan.apply(
                server: server,
                timeout: @options.fetch(:timeout),
                compensate: @options.fetch(:compensate)
              )
            if @options[:switch]
              server.switch_client(
                client: @options.fetch(:switch),
                session: @result.created_refs.fetch("session"),
                timeout: @options.fetch(:timeout)
              )
            end
            if @options[:attach]
              terminal = attachment_terminal
              unless terminal
                raise TransportError.new("interactive terminal required", phase: :terminal)
              end

              result =
                server.attach(
                  session: @result.created_refs.fetch("session"),
                  terminal: terminal,
                  term: term
                )
              unless result.success?
                raise TransportError.new("attached terminal client failed", phase: :terminal)
              end
            end
          end
          emit(
            @result.to_h,
            "Workspace created; #{@result.completed_steps.length} steps completed. Shell commands were dispatched."
          )
        end
        0
      rescue Workspace::ConfigError => error
        report(error, kind: "configuration", status: 2)
      rescue Workspace::ApplyError => error
        @result = error.result
        interrupted = %w[Interrupt LibTmux::Cancelled].include?(error.failure_class)
        status = interrupted ? 130 : (@result.uncertain? || !@result.effects.empty? ? 3 : 1)
        report(error, kind: interrupted ? "interrupted" : "application", status: status)
      rescue OptionParser::ParseError, ArgumentError, KeyError
        report(nil, kind: "arguments", status: @result ? 3 : 2)
      rescue Interrupt, LibTmux::Cancelled => error
        report(error, kind: "interrupted", status: 130)
      rescue LibTmux::Error, SystemCallError, IOError => error
        report(
          error,
          kind: version_refusal?(error) ? "tmux_unsupported" : "execution",
          status: @result ? 3 : 1
        )
      end

      private

      def parser
        @parser ||=
          OptionParser.new do |options|
            options.banner =
              "Usage: libtmux-workspace validate|plan|load [options] [FILE]\n" \
                "       libtmux-workspace attach --socket PATH [--timeout SECONDS] SESSION_ID"
            options.on("--json", "Write structured JSON to stdout") { @json = true }
            options.on(
              "--socket PATH",
              "Existing tmux server socket for load, plan --live or attach",
              "Required for attach. Otherwise defaults to LIBTMUX_SOCKET_PATH,",
              "then LIBTMUX_SOCKET, then the",
              "server TMUX names, then tmux's default socket"
            ) { |value| @options[:socket] = value }
            options.on("--live", "Acquire a snapshot before planning") { @options[:live] = true }
            options.on(
              "--timeout SECONDS",
              Float,
              "Per-operation apply/capture/switch/session lookup deadline (default: 5)"
            ) { |value| @options[:timeout] = value }
            options.on(
              "--compensate",
              "Attempt guarded cleanup of positively created resources on failure"
            ) { @options[:compensate] = true }
            options.on("--attach", "Attach after load using the terminal on stdin and stdout") do
              @options[:attach] = true
            end
            options.on(
              "--switch CLIENT",
              "Switch the explicit current client after successful load"
            ) { |value| @options[:switch] = value }
            options.on(
              "--expand-environment",
              "Expand ${NAME} in paths/environment using explicit --env values"
            ) { @options[:expand_environment] = true }
            options.on(
              "--env NAME=VALUE",
              "Supply a substitution value or HOME for ~ in start_directory"
            ) do |value|
              name, contents = value.split("=", 2)
              raise ArgumentError unless contents && /\A[A-Za-z_][A-Za-z0-9_]*\z/.match?(name)
              raise ArgumentError if @options.fetch(:environment).key?(name)

              @options.fetch(:environment)[name] = contents
            end
            options.on("-h", "--help", "Show supported commands and options") do
              @options[:help] = true
            end
            options.on("--version", "Show the installed gem version") { @options[:version] = true }
          end
      end

      def help
        @out.puts(parser)
        0
      end

      def version
        @out.puts(VERSION)
        0
      end

      def validate_arguments(command)
        raise ArgumentError if @arguments.length > 1
        unless @options.fetch(:timeout).finite? && @options.fetch(:timeout).positive?
          raise ArgumentError
        end
        raise ArgumentError if @options[:attach] && @options[:switch]
        if @options[:switch]
          client = @options.fetch(:switch)
          raise ArgumentError unless client.bytesize.between?(1, 1024) && !client.b.include?("\0")
        end
        if command != "load" && (@options[:attach] || @options[:switch] || @options[:compensate])
          raise ArgumentError
        end
        raise ArgumentError if @options[:live] && command != "plan"
        live = %w[load attach].include?(command) || @options[:live]
        raise ArgumentError if @options.key?(:socket) && @options[:socket].empty?
        raise ArgumentError if !live && @options[:socket]
      end

      def attach_existing
        if @json ||
             @options.values_at(:live, :attach, :switch, :compensate, :expand_environment).any? ||
             !@options.fetch(:environment).empty?
          @argument_message = "Attach accepts --socket and --timeout; use --help for usage."
          raise ArgumentError
        end
        id = @arguments.first
        unless @arguments.length == 1 && /\A\$(?:0|[1-9][0-9]*)\z/.match?(id)
          @argument_message = "Provide one numeric session ID, for example '$1'."
          raise ArgumentError
        end

        unless @options[:socket] && !@options[:socket].empty?
          @argument_message = "Provide --socket PATH for the server that owns the session ID."
          raise ArgumentError
        end
        validate_arguments("attach")
        terminal = attachment_terminal
        unless terminal
          return attachment_error("Attach requires an interactive terminal on stdin and stdout.")
        end
        term = attachment_term

        with_server do |server|
          session =
            server
              .list_sessions(timeout: @options.fetch(:timeout))
              .find { |candidate| candidate.id == id }
          unless session
            return attachment_error("The session ID was not found on the selected tmux server.")
          end

          result = server.attach(session: session.ref, terminal: terminal, term: term)
          unless result.success?
            return attachment_error("The tmux terminal client failed to attach.")
          end
        end
        0
      end

      def attachment_term
        term = @environment["TERM"]
        return term if LibTmux::Server.valid_terminal_type?(term)

        @argument_message = "Set TERM to the terminal type before attaching."
        raise ArgumentError
      end

      def attachment_terminal
        input = $stdin
        return unless input.tty? && @out.is_a?(IO) && @out.tty? && input.stat.rdev == @out.stat.rdev

        # tmux needs the actual terminal device on both streams.
        [input, @out].find do |stream|
          (stream.fcntl(Fcntl::F_GETFL) & Fcntl::O_ACCMODE) == Fcntl::O_RDWR
        end
      end

      def attachment_error(message)
        @err.puts(message)
        1
      end

      def configuration_file
        return File.expand_path(@arguments.first, @directory) if @arguments.first

        candidates =
          %w[.tmuxp.yaml .tmuxp.yml .tmuxp.json]
            .map { |name| File.join(@directory, name) }
            .select { |path| File.exist?(path) }
        unless candidates.length == 1
          @argument_message =
            "Provide a configuration file; discovery requires exactly one .tmuxp.yaml, .tmuxp.yml or .tmuxp.json."
          raise ArgumentError
        end
        candidates.first
      end

      def with_server(&block)
        LibTmux::Server.open(endpoint: endpoint, &block)
      end

      # --socket wins; otherwise the core reads the variables, TMUX and tmux's default.
      def endpoint
        socket = @options[:socket]
        LibTmux::Endpoint.new(
          socket_path: (expand_socket(socket) if socket),
          environment: @environment
        )
      rescue ArgumentError => error
        @argument_message = "Invalid arguments: #{error.message}."
        raise
      end

      # File.expand_path puts the user it cannot find in its message.
      def expand_socket(socket)
        File.expand_path(socket, @directory)
      rescue ArgumentError
        raise ArgumentError,
              "--socket cannot be expanded to a path; its leading ~ names no home directory"
      end

      def human_plan(plan)
        (
          ["#{plan.mode}: #{plan.steps.length} ordered steps"] +
            plan.steps.map do |step|
              "#{step.id}. #{step.operation} #{step.target} (#{step.effect})"
            end
        ).join("\n")
      end

      def emit(value, human)
        @out.puts(@json ? JSON.generate(value) : human)
      end

      # A refusal before dispatch sent nothing, and its message says what to
      # change, so it replaces the generic failure line.
      def pre_dispatch_refusal?(error)
        error.is_a?(LibTmux::UnsupportedFeatureError) && error.phase == :admission &&
          error.delivery == :not_sent
      end

      # Only a refusal that names the tmux floor carries the machine code.
      def version_refusal?(error)
        LibTmux::Internal::TmuxVersion.refusal?(error)
      end

      def report(error, kind:, status:)
        message =
          if kind == "arguments"
            @argument_message || "Invalid arguments; use --help for supported options."
          elsif error.is_a?(Workspace::ConfigError) || error.is_a?(Workspace::ApplyError) ||
                pre_dispatch_refusal?(error)
            error.message
          else
            "Workspace #{kind} failed#{error ? " (#{error.class})" : ""}."
          end
        value = { "error" => { "kind" => kind, "message" => message, "exit_status" => status } }
        if error.is_a?(LibTmux::Error)
          value.fetch("error")["delivery"] = error.delivery.to_s
          value.fetch("error")["phase"] = error.phase&.to_s
        end
        if error.is_a?(Workspace::ApplyError)
          details = value.fetch("error")
          details["failure_class"] = error.failure_class
          details["path"] = error.path if error.path
          details["expected"] = error.expected if error.expected
        end
        value["result"] = @result.to_h if @result
        if @json
          @out.puts(JSON.generate(value))
        else
          @err.puts(message)
          @err.puts(JSON.generate(@result.to_h)) if @result
        end
        status
      end
    end
  end
end
