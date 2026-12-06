# frozen_string_literal: true

require "fcntl"
require "libtmux/server"
require "libtmux/child"
require "libtmux/socket_readiness"

module LibTmux
  class Server
    # Starts a foreground daemon on a new private endpoint. Close owns its exit.
    # No session is created; the default config is empty. Startup blocks.
    def self.start(**options, &block)
      Internal.const_get(:OwnedServer, false).open(**options, &block)
    end

    def owned?
      false
    end
  end

  module Internal
    class OwnedDaemon
      attr_reader :endpoint

      def initialize(executable:, config:, timeout:, cancel:, env:, endpoint: nil)
        unless timeout.is_a?(Numeric) && timeout.finite? && timeout.positive?
          raise ArgumentError, "startup timeout must be positive and finite"
        end
        if cancel && (!cancel.respond_to?(:reader) || !cancel.respond_to?(:cancelled?))
          raise ArgumentError, "cancel must provide a cancellation reader and state"
        end
        if config && (!config.is_a?(String) || config.empty? || config.include?("\0"))
          raise ArgumentError, "config must be a nonempty filename without NUL"
        end
        config = config ? File.expand_path(config) : File::NULL
        raise ArgumentError, "config must be a readable regular file" unless File.file?(config) && File.readable?(config) || config == File::NULL

        @owner_pid = Process.pid
        @mutex = Mutex.new
        @closed = false
        failure = nil
        deadline = clock + timeout
        begin
          Thread.handle_interrupt(Exception => :never) do
            begin
              check_cancel(cancel)
              if endpoint
                endpoint.__send__(:prepare_directory)
                directory = File.join(File.dirname(endpoint.socket_path), ".libtmux-#{SecureRandom.hex(5)}")
                Dir.mkdir(directory, 0o700)
                @directory = directory
              else
                @directory = Dir.mktmpdir("libtmux-ruby-server-")
              end
              @launch_endpoint = Endpoint.new(socket_path: File.join(@directory, "socket"),
                executable: endpoint ? endpoint.executable : executable, env: endpoint ? endpoint.environment : env)
              @endpoint = endpoint || @launch_endpoint
              if @launch_endpoint.socket_path.bytesize > 103 || @endpoint.socket_path.bytesize > 103
                raise UnsupportedFeatureError.new("owned Unix socket path exceeds the platform limit", phase: :startup)
              end
              Internal::TmuxVersion.executable(@endpoint.executable) do |argv|
                ProcessExecutor.new.run(argv, env: @endpoint.environment, replace_env: true, timeout: deadline - clock, cancel: cancel)
              end
              @readiness = SocketReadiness.new(@directory)
              @child = OwnedChild.new
              pid = nil
              begin
                check_cancel(cancel)
                check_deadline(deadline)
                pid = Process.spawn(@endpoint.environment,
                  @endpoint.executable, "-u", "-D", *@readiness.arguments, "-S", @launch_endpoint.socket_path, "-f", config,
                  in: File::NULL, out: File::NULL, err: File::NULL, close_others: true, unsetenv_others: true, **@readiness.spawn_options)
              rescue SystemCallError, IOError => error
                raise TransportError.new("owned daemon could not start (#{error.class})", phase: :spawn), cause: nil
              ensure
                @child.spawned(pid)
              end
              Thread.handle_interrupt(Exception => :immediate) { await_ready(deadline, cancel) }
              @readiness.close
              @readiness.remove_files(@child.pid)
              @socket_stat = File.lstat(@launch_endpoint.socket_path)
              # Keep the inode allocated until published-path cleanup finishes.
              @retained_socket = File.join(@directory, "identity")
              File.link(@launch_endpoint.socket_path, @retained_socket)
              # Atomic publication refuses existing endpoints, including concurrent owners.
              File.link(@launch_endpoint.socket_path, @endpoint.socket_path) if endpoint
              @published = true
            rescue Exception => error
              failure = error
              begin
                close
              rescue Exception => cleanup
                failure = CleanupError.new(body_error: failure, cleanup_error: cleanup, recovery: self)
              end
            end
          end
        rescue Exception => deferred
          failure ||= deferred
        end
        if failure
          begin
            Thread.handle_interrupt(Exception => :never) { close }
          rescue Exception => cleanup
            failure = CleanupError.new(body_error: failure, cleanup_error: cleanup, recovery: self)
          end
          raise failure
        end
      end

      def close
        if Process.pid != @owner_pid
          @child&.detach
          @readiness&.close
          return nil
        end
        Thread.handle_interrupt(Exception => :never) do
          @mutex.synchronize do
            return nil if @closed

            errors = []
            deadline = clock + 0.5
            attempt(errors, "readiness close") { @readiness&.close }
            if @child
              attempt(errors, "daemon retirement") do
                begin
                  unless @child.observed? || @child.complete?
                    @child.signal("TERM")
                    @child.wait_observed([0.05, deadline - clock].min.clamp(0, 0.05))
                    @child.signal("KILL") unless @child.observed? || @child.complete?
                  end
                ensure
                  @child.finish_signalling
                end
                unless @child.join((deadline - clock).clamp(0, 0.5))
                  raise DeadlineExceeded.new("owned daemon has not retired; retry close", phase: :retire, pid: @child.pid)
                end
              end
              attempt(errors, "observer close") { @child.close } if @child.complete?
            end
            if !@child || @child.complete?
              attempt(errors, "startup log removal") { @readiness&.remove_files(@child&.pid) }
              attempt(errors, "socket removal") do
                remove_socket(@endpoint.socket_path) if @published
                remove_socket(@launch_endpoint.socket_path) if @launch_endpoint
                remove_socket(@retained_socket) if @retained_socket
              end
              attempt(errors, "owned directory removal") do
                Dir.rmdir(@directory) if @directory && File.exist?(@directory)
              end
            end
            @closed = errors.empty?
            if @child&.complete? && !@observer_fault_reported
              [@child.retirement_error, @child.observation_error].compact.each do |error|
                errors << "owned child observation or retirement failed (#{error.class})"
              end
              @observer_fault_reported = true
            end
            unless errors.empty?
              raise TransportError.new("owned daemon cleanup failed", phase: :retire,
                pid: @child&.pid, delivery: @child&.pid ? :possibly_sent : :not_sent, cleanup_errors: errors)
            end
          end
        end
        nil
      end

      private

      def remove_socket(path)
        stat = File.lstat(path)
        return if @socket_stat && [stat.dev, stat.ino] != [@socket_stat.dev, @socket_stat.ino]

        File.unlink(path)
      rescue Errno::ENOENT
        nil
      end

      def await_ready(deadline, cancel)
        loop do
          if @child.observed? || @child.observation_error || @child.complete?
            raise TransportError.new("owned tmux daemon exited before becoming ready", phase: :startup,
              pid: @child.pid, delivery: :possibly_sent)
          end
          if @readiness.ready?(@child)
            check_deadline(deadline)
            return
          end

          check_cancel(cancel)
          check_deadline(deadline)
          readers = [@readiness.reader, @child.reader]
          readers << cancel.reader if cancel
          IO.select(readers, nil, nil, [deadline - clock, 0].max)
        end
      rescue IOError, SystemCallError
        raise TransportError.new("owned daemon readiness failed", phase: :startup,
          pid: @child.pid, delivery: :possibly_sent), cause: nil
      end

      def check_cancel(cancel)
        return unless cancel&.cancelled?

        raise Cancelled.new("owned daemon startup cancelled", phase: :startup,
          delivery: @child&.pid ? :possibly_sent : :not_sent, pid: @child&.pid)
      end

      def check_deadline(deadline)
        return if clock < deadline

        raise DeadlineExceeded.new("owned daemon startup exceeded deadline", phase: :startup,
          delivery: @child&.pid ? :possibly_sent : :not_sent, pid: @child&.pid)
      end

      def clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def attempt(errors, operation)
        yield
      rescue Exception => error
        errors << "#{operation} failed (#{error.class})"
        errors.concat(error.cleanup_errors) if error.is_a?(Error)
      end

    end

    class OwnedServer < Server
      def initialize(executable: "tmux", config: nil, timeout: 5.0, cancel: nil, env: nil, endpoint: nil, **options)
        raise ArgumentError, "endpoint must be an Endpoint" if endpoint && !endpoint.is_a?(Endpoint)
        if endpoint && (executable != "tmux" || env)
          raise ArgumentError, "endpoint cannot be combined with executable or env options"
        end
        begin
          Thread.handle_interrupt(Exception => :never) do
            @startup_budget = operation_budget(timeout, cancel)
            @daemon = OwnedDaemon.new(executable: executable, config: config, timeout: timeout, cancel: cancel, env: env || ENV, endpoint: endpoint)
            super(endpoint: @daemon.endpoint, **options)
            @binding_ready = true
            @startup_budget.options
            Thread.handle_interrupt(Exception => :immediate) { nil }
          end
        rescue Exception => failure
          begin
            Thread.handle_interrupt(Exception => :never) { close }
          rescue Exception => cleanup
            failure = CleanupError.new(body_error: failure, cleanup_error: cleanup, recovery: self)
          end
          raise failure
        ensure
          @startup_budget = nil
        end
      end

      def owned?
        true
      end

      def close
        failure = nil
        begin
          Thread.handle_interrupt(Exception => :never) do
            begin
              super if @binding_ready
            rescue Exception => error
              failure = error
            ensure
              begin
                @daemon&.close
              rescue Exception => cleanup
                failure = failure ? CleanupError.new(body_error: failure, cleanup_error: cleanup, recovery: self) : cleanup
              end
            end
          end
        rescue Exception => deferred
          failure ||= deferred
        end
        raise failure if failure

        nil
      end

      private

      def version_probe_options(timeout)
        remaining = @startup_budget.options
        remaining.merge(timeout: [timeout, remaining.fetch(:timeout)].min)
      end
    end
    private_constant :SocketReadiness, :OwnedDaemon, :OwnedServer
  end
end
