# frozen_string_literal: true

require "libtmux/mcp"
require "optparse"

module LibTmux
  module MCP
    class CLI
      # The tmux server --start-session asked for did not come up.
      class StartError < StandardError
      end
      private_constant :StartError

      SESSION_NAME = /\A[A-Za-z0-9][A-Za-z0-9_-]{0,127}\z/
      private_constant :SESSION_NAME

      def self.run(arguments, input: $stdin, out: $stdout, err: $stderr, environment: ENV)
        new(arguments, input, out, err, environment).run
      end

      def initialize(arguments, input, output, error, environment = ENV)
        @arguments, @input, @output, @error, @environment =
          arguments.dup,
          input,
          output,
          error,
          environment
        @options = {
          endpoint_name: "local",
          executable: "tmux",
          tools: Catalog::READ_ONLY.dup,
          timeout: 5.0,
          concurrency: 4,
          max_requests: 32,
          max_frame_bytes: 1 << 20,
          max_output_bytes: 1 << 22,
          max_response_bytes: 1 << 20,
          enrollments: [],
          enrollment_timeout: 60.0
        }
        @setup_files, @enrollment_tasks = [], []
      end
      private_class_method :new

      def run
        parser.parse!(@arguments)
        if @options[:help] || @options[:version]
          @output.puts(@options[:help] ? parser : VERSION)
          return 0
        end
        validate_arguments
        endpoint = build_endpoint
        Async do |task|
          begin
            serve(endpoint, task)
            0
          rescue Interrupt, LibTmux::Cancelled => error
            report("MCP interrupted; dispatched effects may remain.", 130, failure: error)
          rescue StartError => error
            report("MCP #{error.message}.", 1, failure: error)
          rescue StandardError => error
            if error.is_a?(LibTmux::UnsupportedFeatureError) && error.phase == :admission &&
                 error.delivery == :not_sent
              report("MCP refused to start: #{error.message}.", 1, failure: error)
            else
              report(
                "MCP execution failed (#{error.class}); dispatched effects may remain.",
                1,
                failure: error
              )
            end
          end
        end.wait
      rescue OptionParser::ParseError, ArgumentError => error
        report(
          @invalid_endpoint || "Invalid arguments; use --help for supported options.",
          2,
          failure: error
        )
      rescue Interrupt, LibTmux::Cancelled => error
        report("MCP interrupted; dispatched effects may remain.", 130, failure: error)
      rescue StandardError => error
        report("MCP startup failed (#{error.class}).", 1, failure: error)
      end

      private

      # --socket and --socket-name win; otherwise the core reads the variables,
      # TMUX and tmux's default.
      def build_endpoint
        socket_path = @options[:socket_path]
        socket_path = expand_socket(socket_path) unless socket_path.nil? || socket_path.empty?
        Endpoint.new(
          socket_path: socket_path,
          socket_name: @options[:socket_name],
          executable: @options.fetch(:executable),
          environment: @environment
        )
      rescue ArgumentError => error
        @invalid_endpoint = "Invalid arguments: #{error.message}."
        raise
      end

      # File.expand_path puts the user it cannot find in its message.
      def expand_socket(socket)
        File.expand_path(socket)
      rescue ArgumentError
        raise ArgumentError,
              "--socket cannot be expanded to a path; its leading ~ names no home directory"
      end

      def serve(endpoint, task)
        started = start_session(endpoint)
        failure = nil
        begin
          serve_endpoint(endpoint, task)
        rescue Exception => error
          failure = error
        ensure
          if started && !@options[:keep]
            begin
              stop_started_server(endpoint, started)
            rescue Exception => error
              if failure
                ProcessIdentity.attach_cleanup(
                  failure,
                  ["MCP could not stop the tmux server it started (#{error.class})"]
                )
              else
                failure = error
              end
            end
          end
        end
        raise failure if failure
      end

      # With --start-session and no server answering at the endpoint, starts
      # one with an empty configuration that holds the session, and answers its
      # pid. A server that answers is borrowed as it is, so the option never
      # changes a server it did not start.
      def start_session(endpoint)
        name = @options[:start_session]
        return nil if name.nil? || answering?(endpoint)

        directory = File.dirname(endpoint.socket_path)
        # tmux makes this directory itself for a socket named with -L, not for -S.
        if File.basename(directory) == "tmux-#{Process.uid}" && !File.exist?(directory)
          Dir.mkdir(directory, 0o700)
        end
        argv = [
          endpoint.executable,
          "-S",
          endpoint.socket_path,
          "-f",
          File::NULL,
          "new-session",
          "-d",
          "-s",
          name
        ]
        result =
          Internal::ProcessExecutor.new.run(
            argv,
            timeout: @options.fetch(:timeout),
            discard_stdout: true
          )
        reason =
          result
            .stderr
            .dup
            .force_encoding(Encoding::UTF_8)
            .scrub
            .lines
            .first
            .to_s
            .gsub(/[[:cntrl:]]/, " ")
            .strip
            .byteslice(0, 200)
            .to_s
            .scrub
        failure =
          StartError.new(
            "could not start session #{name}: #{reason.empty? ? "tmux started no server" : reason}"
          )
        raise failure unless result.success?

        begin
          Server.open(endpoint: endpoint) do |server|
            begin
              server_pid(server)
            rescue Exception
              # Started moments ago: a failure here must not leave it running.
              server.kill(timeout: @options.fetch(:timeout))
              raise
            end
          end
        rescue TargetNotFoundError
          # tmux 3.7c and older exit with status 0 when they cannot create the socket.
          raise failure
        end
      end

      def answering?(endpoint)
        Server.open(endpoint: endpoint) { true }
      rescue TargetNotFoundError
        false
      end

      def server_pid(server)
        server.display('#{pid}', timeout: @options.fetch(:timeout)).text.strip
      end

      # Stops the server this process started, and only that one: when the
      # socket now answers with another pid, the one it started is already gone.
      def stop_started_server(endpoint, pid)
        Server.open(endpoint: endpoint) do |server|
          server.kill(timeout: @options.fetch(:timeout)) if server_pid(server) == pid
        end
      rescue TargetNotFoundError
        nil
      end

      def serve_endpoint(endpoint, task)
        Server.open(endpoint: endpoint) do |server|
          LibTmux::Async.open(server: server, parent: task) do |scope|
            app =
              Application.new(
                server: scope.server,
                endpoint_name: @options.fetch(:endpoint_name),
                enabled_tools: @options.fetch(:tools).uniq,
                request_timeout: @options.fetch(:timeout),
                max_response_bytes: @options.fetch(:max_response_bytes)
              )
            failure = transport = nil
            begin
              prepare_enrollments(app, scope.server, task)
              transport =
                StdioTransport.new(
                  server: app.sdk_server,
                  parent: task,
                  input: @input,
                  output: @output,
                  concurrency: @options.fetch(:concurrency),
                  max_requests: @options.fetch(:max_requests),
                  max_frame_bytes: @options.fetch(:max_frame_bytes),
                  max_output_bytes: @options.fetch(:max_output_bytes),
                  request_timeout: @options.fetch(:timeout)
                )
              transport.run
            rescue Exception => error
              failure = error
            ensure
              [
                -> { transport&.close },
                -> { close_enrollments },
                -> { app.close }
              ].each do |cleanup|
                begin
                  cleanup.call
                rescue Exception => error
                  if failure
                    ProcessIdentity.attach_cleanup(failure, ["MCP cleanup failed (#{error.class})"])
                    diagnostic("MCP cleanup also failed (#{error.class}).", failure: failure)
                  end
                  failure ||= error
                end
              end
            end
            raise failure if failure
          end
        end
      end

      def prepare_enrollments(app, server, task)
        return if @options.fetch(:enrollments).empty?

        panes =
          server.list_panes(timeout: @options.fetch(:timeout)).to_h { |pane| [pane.id, pane.ref] }
        @options
          .fetch(:enrollments)
          .each do |id, path|
            reference = panes[id]
            unless reference
              raise TargetNotFoundError.new("enrollment pane does not exist", phase: :admission)
            end

            invitation =
              app.invite_shell(
                reference,
                timeout: @options.fetch(:timeout),
                expires_in: @options.fetch(:enrollment_timeout)
              )
            arguments =
              invitation.shell_arguments.map do |value|
                if value.include?("\0") || value.include?("\n") || value.include?("\r")
                  raise ArgumentError
                end

                "'#{value.gsub("'") { %q('\'') }}'"
              end
            owned = publish_setup_file(path, "source #{arguments.join(" ")}\n")
            child =
              ::Async::Task.new(task) do
                begin
                  app.accept_shell(invitation)
                rescue LibTmux::Cancelled, ::Async::Cancel => error
                  unless @enrollment_stopping
                    diagnostic("Shell enrollment was cancelled.", failure: error)
                  end
                rescue StandardError => error
                  unless @enrollment_stopping
                    diagnostic("Shell enrollment failed (#{error.class}).", failure: error)
                  end
                ensure
                  remove_setup_file(owned)
                end
              end
            @enrollment_tasks << child
            child.run
          end
      end

      def publish_setup_file(path, command)
        temporary = File.join(File.dirname(path), ".libtmux-ruby-shell-#{SecureRandom.hex(16)}")
        owned = staging = nil
        Thread.handle_interrupt(Exception => :never) do
          File.open(temporary, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
            staging = [temporary, file.stat]
            @setup_files << staging
            file.chmod(0o600)
            file.write(command)
          end
          # A hard link publishes the complete file and refuses existing names.
          File.link(temporary, path)
          owned = [path, staging.last]
          @setup_files << owned
        end
        remove_setup_file(staging)
        owned
      end

      def remove_setup_file(owned)
        path, identity = owned
        begin
          current = File.lstat(path)
          File.unlink(path) if [current.dev, current.ino] == [identity.dev, identity.ino]
        rescue Errno::ENOENT
          nil
        end
        @setup_files.delete(owned)
      end

      def close_enrollments
        @enrollment_stopping = true
        errors = []
        interrupted = nil
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.5
        actions =
          @enrollment_tasks.map do |child|
            lambda do
              child.cancel unless child.finished?
              child.wait(
                timeout: [deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max
              )
            end
          end
        actions.concat(@setup_files.dup.map { |owned| -> { remove_setup_file(owned) } })
        actions.each do |action|
          begin
            action.call
          rescue ::Async::Cancel => error
            interrupted ||= error
            retry if Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
            errors << "shell setup retirement was interrupted"
          rescue Exception => error
            errors << "shell setup retirement failed (#{error.class})"
          end
        end
        @enrollment_tasks.reject!(&:finished?)
        errors << "shell enrollment tasks remain active" unless @enrollment_tasks.empty?
        if interrupted
          ProcessIdentity.attach_cleanup(interrupted, errors) unless errors.empty?
          raise interrupted
        end
        unless errors.empty?
          raise TransportError.new(
                  "shell setup cleanup remains pending",
                  phase: :retire,
                  cleanup_errors: errors
                )
        end

        nil
      end

      def parser
        @parser ||=
          OptionParser.new do |options|
            options.banner = "Usage: libtmux-mcp [--socket PATH | --socket-name NAME] [options]"
            options.on(
              "--socket PATH",
              "Borrow the tmux server at this Unix socket",
              "Default: LIBTMUX_SOCKET_PATH, then LIBTMUX_SOCKET, then the",
              "server TMUX names, then tmux's default socket"
            ) { |value| @options[:socket_path] = value }
            options.on(
              "--socket-name NAME",
              "Borrow the tmux server with this socket name",
              "Not with --socket"
            ) { |value| @options[:socket_name] = value }
            options.on(
              "--start-session NAME",
              "When no tmux server answers at the socket, start one with an",
              "empty configuration that holds session NAME, and stop it at",
              "exit. A server that answers is borrowed as it is"
            ) { |value| @options[:start_session] = value }
            options.on(
              "--keep",
              "With --start-session, leave the server it started running at exit"
            ) { @options[:keep] = true }
            options.on("--endpoint NAME", "Public endpoint alias (default: local)") do |value|
              @options[:endpoint_name] = value
            end
            options.on(
              "--tmux EXECUTABLE",
              "Resolve and pin this tmux executable at startup"
            ) { |value| @options[:executable] = value }
            options.on(
              "--enable-tool NAME",
              "Enable one additional tool; repeat as needed"
            ) { |value| @options.fetch(:tools) << value }
            options.on(
              "--enroll-pane %ID=FILE",
              "Write a private zsh setup file for this exact pane; requires tmux_run"
            ) do |value|
              id, path = value.split("=", 2)
              unless id && /\A%\d+\z/.match?(id) && path && !path.empty? && path.bytesize <= 4096 &&
                       !/[\0\r\n]/.match?(path)
                raise ArgumentError
              end

              @options.fetch(:enrollments) << [id.freeze, File.expand_path(path).freeze].freeze
            end
            options.on(
              "--enrollment-timeout SECONDS",
              Float,
              "Setup file lifetime, at most 300 seconds (default: 60)"
            ) { |value| @options[:enrollment_timeout] = value }
            options.on("--timeout SECONDS", Float, "Total request deadline (default: 5)") do |value|
              @options[:timeout] = value
            end
            options.on("--concurrency COUNT", Integer, "Active requests (default: 4)") do |value|
              @options[:concurrency] = value
            end
            options.on(
              "--max-requests COUNT",
              Integer,
              "Active plus waiting requests (default: 32)"
            ) { |value| @options[:max_requests] = value }
            options.on(
              "--max-frame-bytes BYTES",
              Integer,
              "Input frame limit (default: 1048576)"
            ) { |value| @options[:max_frame_bytes] = value }
            options.on(
              "--max-output-bytes BYTES",
              Integer,
              "Queued protocol output limit (default: 4194304)"
            ) { |value| @options[:max_output_bytes] = value }
            options.on(
              "--max-response-bytes BYTES",
              Integer,
              "Structured tool response limit (default: 1048576)"
            ) { |value| @options[:max_response_bytes] = value }
            options.on("--version", "Print the gem version") { @options[:version] = true }
            options.on("-h", "--help", "Show supported options") { @options[:help] = true }
          end
      end

      def validate_arguments
        raise ArgumentError unless @arguments.empty?
        raise ArgumentError if @options[:socket_path] && @options[:socket_name]
        if @options[:start_session] && !SESSION_NAME.match?(@options[:start_session])
          raise ArgumentError
        end
        raise ArgumentError if @options[:keep] && !@options[:start_session]
        unless @options.fetch(:tools).all? { |name| Catalog::NAMES.include?(name) }
          raise ArgumentError
        end
        unless /\A[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\z/.match?(@options.fetch(:endpoint_name))
          raise ArgumentError
        end
        unless @options.fetch(:timeout).finite? && @options.fetch(:timeout).positive?
          raise ArgumentError
        end
        lifetime = @options.fetch(:enrollment_timeout)
        raise ArgumentError unless lifetime.finite? && lifetime.positive? && lifetime <= 300
        enrollments = @options.fetch(:enrollments)
        raise ArgumentError unless enrollments.length <= 8
        unless enrollments.map(&:first).uniq.length == enrollments.length &&
                 enrollments.map(&:last).uniq.length == enrollments.length
          raise ArgumentError
        end
        raise ArgumentError if !enrollments.empty? && !@options.fetch(:tools).include?("tmux_run")
        %i[
          concurrency
          max_requests
          max_frame_bytes
          max_output_bytes
          max_response_bytes
        ].each { |key| raise ArgumentError unless @options.fetch(key).positive? }
        raise ArgumentError unless [@input, @output].all? { |io| io.is_a?(IO) && !io.closed? }
      end

      def report(message, status, failure: nil)
        diagnostic(message, failure: failure)
        status
      end

      def diagnostic(message, failure: nil)
        @error.puts(message)
      rescue Exception => error
        if failure
          ProcessIdentity.attach_cleanup(failure, ["MCP diagnostic failed (#{error.class})"])
        end
        nil
      end
    end
  end
end
