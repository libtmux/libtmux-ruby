# frozen_string_literal: true

require_relative "endpoint"
require_relative "process"
require_relative "metadata"
require_relative "entity"
require_relative "tmux_version"
require_relative "native_guard"

module LibTmux
  # Connects to an existing endpoint. Closing retires clients, never the daemon.
  #
  # A server is bound to one tmux executable and one Unix socket. It keeps a
  # private link to the socket it bound, so commands never reach a different
  # daemon that later takes over the same path. An {EntityRef} is valid only on
  # the server that issued it; another server raises {TargetNotFoundError}.
  #
  # Methods that run a tmux command take `timeout:` and `cancel:`. The typed
  # methods raise {CommandError} when tmux rejects a command, and a listing
  # that fails raises, so an empty array means tmux answered with nothing to
  # list. {#run} and {#run_group} answer their result whatever tmux's exit
  # status. `max_requests:` bounds concurrent commands and `max_controls:`
  # bounds control connections; a call past either limit raises
  # {CapacityError} instead of waiting. After {#close} the server refuses new
  # requests with {ClosedError}, and {#diagnostics} still answers. A forked
  # child can close an inherited server but cannot use it.
  #
  # # What is on here
  #
  # The methods fall into the groups below. A {Session}, {Window}, or {Pane}
  # carries the operations on that one thing.
  #
  # **Connecting.** Binding an endpoint that already exists takes the
  # constructor or the open class method, and open with a block closes the
  # server when the block ends. Given no `endpoint:`, `socket_path:` or
  # `socket_name:`, both bind the socket {Endpoint#initialize Endpoint.new}
  # picks from `LIBTMUX_SOCKET_PATH`, `LIBTMUX_SOCKET`, `TMUX` and tmux's
  # default socket, in that order. Starting a private daemon instead creates no
  # session, and the started server owns the daemon's exit. A server answers its
  # {Endpoint} and whether it started its daemon, and reports the request and
  # control slots in use, and the limits. Closing retires the server's clients;
  # on an owned server it also stops the daemon. Open a {ControlConnection} to a
  # session.
  #
  # - Bind an endpoint: {#initialize Server.new}, {Server.open}
  # - Start a private daemon: {Server.start}
  # - Read the endpoint: {#endpoint}
  # - Ask whether it started the daemon: {#owned?}
  # - Slots in use and the limits: {#diagnostics}
  # - Retire the clients: {#close}
  # - Open a control connection: {#open_control}
  #
  # **Finding one thing.** Each lookup wraps an {EntityRef} in a handle without
  # running a command. Take the ref from a handle or a snapshot record. A ref of
  # the wrong kind raises {TargetNotFoundError}; one whose entity has gone fails
  # at its first command.
  #
  # - Handles: {#session}, {#window}, {#pane}, {#window_link}
  #
  # **Listing everything.** Listing sessions, windows, or panes answers frozen
  # arrays of handles in numeric ID order, and listing window links answers
  # every {WindowLink}. Listing clients answers one hash per client. Taking a
  # snapshot captures the session, window, and pane tree, and clients with
  # `clients: true`, as one validated {Snapshot}.
  #
  # - Handles: {#list_sessions}, {#list_windows}, {#list_panes}
  # - Window links: {#list_window_links}
  # - Clients: {#list_clients}
  # - One snapshot: {#snapshot}
  #
  # **Querying things and getting around.** A pane search filters the panes of a
  # snapshot with `where:`, a hash of criteria or a {FilterExpr}, and answers a
  # {Selection}; explaining a search answers the plan for a query without
  # running tmux. A {Selection} narrows, tests whether anything matches, and
  # takes a single match, raising {NoMatchError} or {MultipleMatchesError}
  # otherwise, or takes one or nil. Build and compose criteria with
  # {FilterExpr}. A {Snapshot} answers relational questions without another
  # command. Its records follow relations by name: a {SessionSnapshot} reaches
  # `windows`, `panes`, and `current_window`, a {WindowSnapshot} reaches `panes`
  # and `active_pane`, and a {PaneSnapshot} reaches its `window`. A handle reads
  # back as a record, and a record turns into a handle through its ref and the
  # server's lookups. Live handles go down one command at a time and back up
  # through the server.
  #
  # - Search the panes of a snapshot: {#search_panes}
  # - Explain a search without running tmux: {#explain_panes}
  # - Narrow: {Selection#where}, {Selection#select}, {Selection#filter},
  #   {Selection#reject}
  # - Test: {Selection#exists?}
  # - Take one: {Selection#one}
  # - Take one or nil: {Selection#one_or_nil}
  # - Build criteria: {FilterExpr.build}, {FilterExpr.from_json}
  # - Compose criteria: {FilterExpr#and}, {FilterExpr#or}, {FilterExpr#not}
  # - Read a snapshot's records: {Snapshot#sessions}, {Snapshot#windows},
  #   {Snapshot#panes}, {Snapshot#clients}
  # - Read a handle back as a record: {Entity#snapshot}
  # - Turn a record into a handle: {CapturedRecord#ref}, {#session}, {#window},
  #   {#pane}
  # - Down: {Session#list_windows}, {Session#list_panes}, {Window#list_panes}
  # - Up: {Entity#server}
  #
  # **Changing things.** A new session starts detached. Omit `name:` for a tmux
  # name and `command:` for its default command or shell. Supply an argv
  # array to run a particular program. The call returns the
  # {Session} or, with `receipt: true`, a {CreationReceipt}. Kill stops the tmux
  # server, which closing does only for an owned server. Switching a client
  # points the client named by `client:` at a session.
  #
  # - Create a session: {#new_session}
  # - Stop the tmux server: {#kill}
  # - Point a client at a session: {#switch_client}
  #
  # **Options and hooks.** Ask for {Options} at server scope, or at the global
  # session or window scope, and for {Hooks} at the global session or window
  # scope. Read, set, and unset one variable in the server's global environment.
  #
  # - Options: {#options}
  # - Hooks: {#hooks}
  # - Read a variable: {#environment}
  # - Set a variable: {#set_environment}
  # - Unset a variable: {#unset_environment}
  #
  # **Everything else tmux keeps.** List, read, write, and delete paste buffers.
  # Load a configuration file. Display expands a tmux format; the argument is a
  # format, not literal text. Wait on, signal, lock, or unlock a channel, as
  # `action:` says.
  #
  # - Paste buffers: {#list_buffers}, {#read_buffer}, {#write_buffer},
  #   {#delete_buffer}
  # - Load a configuration file: {#source_file}
  # - Expand a format: {#display}
  # - Wait on a channel: {#wait_for}
  #
  # **Things that need a terminal.** Attaching runs an interactive client on a
  # TTY the caller supplies and keeps, blocks until that client exits, and
  # answers a {TerminalResult}. Cancelling detaches the client and does not stop
  # pane commands.
  #
  # - Attach a client: {#attach}
  #
  # **Running a command.** Anything else tmux can do is reachable by running one
  # command, which takes an argv array and keeps tmux's separators and format
  # semantics, or by running several in one tmux invocation. A {GroupResult}
  # cannot attribute the client's final status to a single step.
  #
  # - Run one command: {#run}
  # - Run several in one invocation: {#run_group}
  class Server
    attr_reader :endpoint

    def self.open(**options)
      return new(**options) unless block_given?

      failure = nil
      result = nil
      begin
        Thread.handle_interrupt(Exception => :never) do
          server = nil
          begin
            server = new(**options)
            Thread.handle_interrupt(Exception => :immediate) { result = yield server }
          rescue Exception => error
            failure = error
          ensure
            begin
              server&.close
            rescue Exception => cleanup
              if failure.is_a?(Error)
                failure.__send__(:attach_cleanup_errors, ["server close failed (#{cleanup.class})"])
              end
              failure ||= cleanup
            end
          end
        end
      rescue Exception => deferred
        failure ||= deferred
      end
      raise failure if failure

      result
    end

    def initialize(
      endpoint: nil,
      socket_path: nil,
      socket_name: nil,
      executable: "tmux",
      max_requests: 32,
      max_controls: 4,
      close_timeout: 0.5,
      version_timeout: 5.0
    )
      if endpoint && (socket_path || socket_name || executable != "tmux")
        raise ArgumentError, "endpoint cannot be combined with socket or executable options"
      end
      raise ArgumentError, "endpoint must be an Endpoint" if endpoint && !endpoint.is_a?(Endpoint)
      unless max_requests.is_a?(Integer) && max_requests.positive?
        raise ArgumentError, "max_requests must be a positive Integer"
      end
      unless max_controls.is_a?(Integer) && max_controls.positive?
        raise ArgumentError, "max_controls must be a positive Integer"
      end
      unless close_timeout.is_a?(Numeric) && close_timeout.finite? && close_timeout.positive?
        raise ArgumentError, "close_timeout must be positive and finite"
      end

      unless version_timeout.is_a?(Numeric) && version_timeout.finite? && version_timeout.positive?
        raise ArgumentError, "version_timeout must be positive and finite"
      end

      @endpoint =
        endpoint ||
          Endpoint.new(socket_path: socket_path, socket_name: socket_name, executable: executable)
      @owner_pid = Process.pid
      @max_requests = max_requests
      @max_controls = max_controls
      @close_timeout = close_timeout
      @mutex = Mutex.new
      @idle = ConditionVariable.new
      @requests = {}
      @controls = []
      @closed = false
      @executor = Internal::ProcessExecutor.new
      @pin = Internal::SocketIdentity.new(@endpoint)
      begin
        @release =
          Internal::TmuxVersion.connected(@pin.command_prefix) do |argv|
            @executor.run(argv, **version_probe_options(version_timeout), discard_stdout: true)
          end
        @pin.record_release(@release)
        argv, marker = Internal::TmuxVersion.fence_check_argv
        Internal::TmuxVersion.verify_fence(
          @executor.run(@pin.command_prefix + argv, **version_probe_options(version_timeout)),
          marker
        )
      rescue Exception
        @pin.close
        raise
      end
    end

    # The daemon's release text, such as "3.7d" or "next-3.9".
    def tmux_version
      @release.text
    end

    # True when the checked daemon accepts control clients (tmux 3.7 and newer).
    def supports_control?
      Internal::Capabilities.capability("control-mode").available?(@release)
    end

    # Read immutable feature and workaround decisions from the bound daemon.
    # This bounded request fires no user hook and never refreshes the server's
    # original version fence. Closed or unavailable servers raise instead of
    # reporting cached support. Async facades use their fiber-aware dispatch.
    def capabilities(timeout: 5.0, cancel: nil)
      identity = bound_daemon_identity(timeout: timeout, cancel: cancel)
      Capabilities.__send__(
        :new,
        binding_key: @pin.key,
        pid: identity.fetch(:pid),
        start_time: identity.fetch(:start_time),
        release: @release
      )
    end

    # Raw tmux arguments retain tmux's separators and format semantics.
    def run(argv, input: "".b, timeout: 5.0, cancel: nil)
      dispatch(argv, input: input, timeout: timeout, cancel: cancel)
    end

    def close
      if Process.pid != @owner_pid
        @requests.each_key(&:close)
        @controls.each(&:close)
        @requests = {}
        @controls = []
        @closed = true
        @pin.close
        return nil
      end

      Thread.handle_interrupt(Exception => :never) do
        @mutex.synchronize do
          if @requests.value?(Thread.current)
            raise ClosedError.new("cannot close a server from its active request", phase: :retire)
          end
          @closed = true
          deadline = monotonic + @close_timeout
          @controls.each { |control| control.__send__(:request_close) }
          @requests.each_key(&:cancel)
          until @requests.empty?
            remaining = deadline - monotonic
            unless remaining.positive?
              raise DeadlineExceeded.new(
                      "server clients have not retired; retry close",
                      phase: :retire,
                      delivery: :possibly_sent
                    )
            end
            @idle.wait(@mutex, remaining)
          end
          @controls.dup.each do |control|
            control.close(timeout: (deadline - monotonic).clamp(0, 0.5))
            @controls.delete(control)
          end
          @pin.close
        end
      end
      nil
    end

    # Returns a frozen local snapshot, including after close. Slots are admitted
    # requests; control connections are retained registrations, not OS clients.
    def diagnostics
      ensure_owner
      @mutex.synchronize do
        {
          admitted_requests: @requests.length,
          reserved_process_slots: @requests.length,
          control_connections: @controls.length,
          closed: @closed,
          limits: {
            max_requests: @max_requests,
            max_controls: @max_controls,
            close_timeout: @close_timeout
          }.freeze
        }.freeze
      end
    end

    def kill(timeout: 5.0, cancel: nil)
      execute_typed(["kill-server"], timeout: timeout, cancel: cancel)
    end

    # Create a session and return its handle, or its creation receipt.
    # tmux through 3.6b replaces `:` and `.` in session names with `_`, so
    # different requests can collide. Exact 3.7 refuses both characters
    # before dispatch. tmux 3.7a through 3.8 preserve them.
    # Read `session.snapshot.name` for the effective name and retain
    # `session.ref` for subsequent targeting by ID.
    # @raise [UnsupportedFeatureError] if exact tmux 3.7 refuses punctuation
    def new_session(
      name: nil,
      command: nil,
      width: nil,
      height: nil,
      window_name: nil,
      cwd: nil,
      environment: {},
      receipt: false,
      timeout: 5.0,
      cancel: nil
    )
      budget = operation_budget(timeout, cancel)
      arguments = ["new-session", "-d", "-P", "-F", creation_format(:session, receipt)]
      arguments.concat(["-s", literal_name(name)]) unless name.nil?
      arguments.concat(["-n", literal_name(window_name)]) if window_name
      { "-x" => width, "-y" => height }.each do |flag, value|
        next if value.nil?
        unless value.is_a?(Integer) && value.positive?
          raise ArgumentError, "dimensions must be positive integers"
        end

        arguments.concat([flag, value.to_s])
      end
      arguments.concat(creation_options(cwd: cwd, environment: environment))
      create_entity(
        :session,
        arguments + creation_command(command),
        receipt: receipt,
        **budget.options
      )
    end

    def list_sessions(timeout: 5.0, cancel: nil)
      list_entities(:session, [], global: true, timeout: timeout, cancel: cancel)
    end

    def list_windows(timeout: 5.0, cancel: nil)
      list_entities(:window, ["-a"], global: true, timeout: timeout, cancel: cancel)
    end

    def list_panes(timeout: 5.0, cancel: nil)
      list_entities(:pane, ["-a"], global: true, timeout: timeout, cancel: cancel)
    end

    def session(ref)
      resolve(ref, :session)
    end

    def window(ref)
      resolve(ref, :window)
    end

    def pane(ref)
      resolve(ref, :pane)
    end

    def open_control(session:, **options)
      session_id = target(session, :session)
      failure = nil
      result = nil
      connection = nil
      keep = false
      begin
        Thread.handle_interrupt(Exception => :never) do
          begin
            @mutex.synchronize do
              ensure_open
              @controls.reject!(&:closed?)
              if @controls.length >= @max_controls
                raise CapacityError.new("server control capacity is exhausted", phase: :admission)
              end
              connection =
                ControlConnection.__send__(:new, binding: @pin, session_id: session_id, **options)
              @controls << connection
            end
            if block_given?
              Thread.handle_interrupt(Exception => :immediate) { result = yield connection }
            else
              Thread.handle_interrupt(Exception => :immediate) { nil }
              result = connection
              keep = true
            end
          rescue Exception => error
            failure = error
          ensure
            if connection && !keep
              begin
                connection.close(timeout: [@close_timeout, 0.5].min)
                @mutex.synchronize { @controls.delete(connection) }
              rescue Exception => cleanup
                if failure.is_a?(Error)
                  failure.__send__(
                    :attach_cleanup_errors,
                    ["control close failed (#{cleanup.class})"]
                  )
                end
                failure ||= cleanup
              end
            end
          end
        end
      rescue Exception => deferred
        failure ||= deferred
      end
      raise failure if failure

      result
    end

    def snapshot(**options)
      ensure_owner
      @mutex.synchronize { ensure_open }
      Internal::Capture.new(self, binding_key: @pin.key).call(**options)
    end

    def search_panes(where: {}, pushdown: :auto, **options)
      Internal::SourceQuery.new(:pane, where: where, pushdown: pushdown).execute(self, **options)
    end

    def explain_panes(where: {}, pushdown: :auto)
      Internal::SourceQuery.new(:pane, where: where, pushdown: pushdown).explain
    end

    private

    def version_probe_options(timeout)
      { timeout: timeout }
    end

    class OperationBudget
      def initialize(timeout, cancel, clock)
        unless timeout.is_a?(Numeric) && timeout.finite?
          raise ArgumentError, "timeout must be finite"
        end
        if cancel && (!cancel.respond_to?(:reader) || !cancel.respond_to?(:cancelled?))
          raise ArgumentError, "cancel must provide a cancellation reader and state"
        end
        @clock, @cancel = clock, cancel
        @deadline = clock.call + timeout
        @dispatched = false
      end

      def options
        delivery = @dispatched ? :possibly_sent : :not_sent
        if @cancel&.cancelled?
          raise Cancelled.new("operation was cancelled", phase: :admission, delivery: delivery)
        end

        remaining = @deadline - @clock.call
        unless remaining.positive?
          raise DeadlineExceeded.new(
                  "operation deadline elapsed",
                  phase: :admission,
                  delivery: delivery
                )
        end
        @dispatched = true
        { timeout: remaining, cancel: @cancel }
      end
    end
    private_constant :OperationBudget

    def self.operation_budget(timeout, cancel)
      OperationBudget.new(timeout, cancel, -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
    end
    private_class_method :operation_budget

    def operation_budget(timeout, cancel)
      OperationBudget.new(timeout, cancel, method(:monotonic))
    end

    class CancellationView
      def initialize(owned, external)
        @owned = owned
        @external = external
      end

      def reader
        @owned.reader
      end

      def cancelled?
        @owned.cancelled? || !!@external&.cancelled?
      end
    end
    private_constant :CancellationView

    def tmux_release
      with_bound_endpoint { |_endpoint, _pin, release| release }
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def ensure_owner
      unless Process.pid == @owner_pid
        raise ClosedError.new("server belongs to another process", phase: :admission)
      end
    end

    # Borrowing adapters may copy these references, but must not suspend or do I/O.
    def with_bound_endpoint
      ensure_owner
      @mutex.synchronize do
        ensure_open
        yield @endpoint, @pin, @release
      end
    end

    def perform_request(cancel:)
      ensure_owner
      if cancel && (!cancel.respond_to?(:reader) || !cancel.respond_to?(:cancelled?))
        raise ArgumentError, "cancel must provide a cancellation reader and state"
      end

      failure = nil
      result = nil
      begin
        Thread.handle_interrupt(Exception => :never) do
          owned = nil
          watcher = nil
          begin
            @mutex.synchronize do
              ensure_open
              if @requests.length >= @max_requests
                raise CapacityError.new("server request capacity is exhausted", phase: :admission)
              end
              owned = Internal::Cancellation.new
              @requests[owned] = Thread.current
            end
            if cancel
              watcher =
                Thread.new do
                  Thread.current.report_on_exception = false
                  IO.select([cancel.reader, owned.reader]) unless cancel.cancelled?
                  owned.cancel if cancel.cancelled?
                rescue IOError, SystemCallError
                  owned.cancel
                end
            end
            view = CancellationView.new(owned, cancel)
            Thread.handle_interrupt(Exception => :immediate) { result = yield view }
          rescue Exception => error
            failure = error
          ensure
            cleanup_errors = retire_request(owned, watcher) if owned
            if cleanup_errors && !cleanup_errors.empty?
              if failure.is_a?(Error)
                failure.__send__(:attach_cleanup_errors, cleanup_errors)
              elsif failure.nil?
                failure =
                  TransportError.new(
                    "server request cleanup failed",
                    phase: :retire,
                    delivery: result ? :observed : :possibly_sent,
                    cleanup_errors: cleanup_errors
                  )
              end
            end
          end
        end
      rescue Exception => deferred
        failure ||= deferred
      end
      raise failure if failure

      result
    end

    def retire_request(owned, watcher)
      errors = []
      begin
        owned.cancel
        watcher&.join(@close_timeout) || errors << "cancellation watcher did not retire" if watcher
      rescue Exception => error
        errors << "cancellation watcher failed (#{error.class})"
      ensure
        begin
          owned.close
        rescue Exception => error
          errors << "cancellation descriptors failed to close (#{error.class})"
        ensure
          @mutex.synchronize do
            @requests.delete(owned)
            @idle.broadcast
          end
        end
      end
      errors
    end

    def ensure_open
      raise ClosedError.new("server is closed", phase: :admission) if @closed
    end

    def validate_argv(argv)
      unless argv.is_a?(Array) && !argv.empty? &&
               argv.all? { |value| value.is_a?(String) && !value.include?("\0") }
        raise ArgumentError, "argv must be a nonempty Array of Strings without NUL"
      end
    end

    def bound_daemon_identity(timeout:, cancel:)
      arguments, marker = Internal::TmuxVersion.daemon_identity_argv
      result = dispatch(arguments, timeout: timeout, cancel: cancel)
      identity = Internal::TmuxVersion.parse_daemon_identity(result, marker)
      unless identity.fetch(:version) == @release.text
        raise ProtocolError.new(
                "tmux did not report the bound daemon identity",
                delivery: :observed,
                phase: :decode
              )
      end

      identity
    end

    # Library operations that repair exact tmux 3.7's break-pane say so here.
    def dispatch(
      argv,
      input: "".b,
      timeout: 5.0,
      cancel: nil,
      repaired_break: false,
      stdout_tail: nil
    )
      ensure_owner
      started = monotonic
      validate_argv(argv)
      if argv.first.start_with?("-")
        raise ArgumentError, "raw commands cannot override endpoint flags"
      end
      raise ArgumentError, "timeout must be finite" unless timeout.is_a?(Numeric) && timeout.finite?
      Internal::NativeGuard.check(argv, @release, repaired_break: repaired_break)
      perform_request(cancel: cancel) do |view|
        fence, marker = Internal::TmuxVersion.fence(@release)
        result =
          @executor.run(
            @pin.command_prefix + fence + argv,
            input: input,
            timeout: timeout - (monotonic - started),
            cancel: view,
            stdout_tail: stdout_tail
          )
        Internal::TmuxVersion.check_fence(result, marker, @release)
      end
    end

    def execute_typed(arguments, repaired_break: false, stdout_tail: nil, **options)
      arguments = encode_arguments(arguments)
      result =
        if repaired_break || stdout_tail
          dispatch(arguments, repaired_break: repaired_break, stdout_tail: stdout_tail, **options)
        else
          run(arguments, **options)
        end
      unless result.success?
        message = "tmux #{arguments.first} failed"
        line = result.stderr.byteslice(0, 240).partition(/[\r\n]/).first
        reason =
          line.force_encoding(Encoding::UTF_8).scrub("?").gsub(/[[:cntrl:]\p{Cf}\p{Zl}\p{Zp}]/, "?")
        message += ": #{reason}" unless reason.empty?
        raise CommandError.new(message, result: result, phase: :command)
      end

      result
    end

    def encode_arguments(arguments)
      validate_argv(arguments)
      # cmd_parse_from_arguments consumes one backslash before a final ';'.
      arguments.map { |value| value.end_with?(";") ? value[0...-1] + "\\;" : value }
    end

    def literal_name(name)
      unless name.is_a?(String) && !name.empty? && !name.include?("\0")
        raise ArgumentError, "name must be a nonempty String without NUL"
      end
      # Exact tmux 3.7 rejects these in session and window names, so the
      # refusal comes before any effect.
      if Internal::Capabilities.workaround("name-separators-rejected").applies?(@release) &&
           name.match?(/[:.]/)
        raise UnsupportedFeatureError.new(
                "tmux 3.7 rejects ':' and '.' in session and window names",
                phase: :admission,
                delivery: :not_sent
              )
      end
      name.gsub("#", "##")
    end

    def creation_command(command)
      command.nil? ? [] : ["--", *pane_command(command)]
    end

    def pane_command(command)
      validate_argv(command)
      raise ArgumentError, "command executable must not be empty" if command.first.empty?

      # A single tmux argument would invoke $SHELL -c instead of execvp.
      command.length == 1 ? ["/usr/bin/env", "--", *command] : command
    end

    def target(ref, kind)
      ensure_owner
      @mutex.synchronize { ensure_open }
      unless ref.is_a?(EntityRef) && ref.kind == kind && ref.binding_key == @pin.key
        raise TargetNotFoundError.new(
                "target does not belong to this server binding",
                phase: :admission
              )
      end
      ref.id
    end

    def resolve(ref, kind)
      target(ref, kind)
      entity_class(kind).__send__(:new, self, ref)
    end

    def entity_class(kind)
      { session: Session, window: Window, pane: Pane, window_link: WindowLink }.fetch(kind)
    end

    def build_entity(kind, id)
      ref = EntityRef.__send__(:new, binding_key: @pin.key, kind: kind, id: id)
      entity_class(kind).__send__(:new, self, ref)
    end

    def id_format(kind)
      "\#{n:#{kind}_id}:\#{#{kind}_id}"
    end

    def creation_format(kind, receipt)
      raise ArgumentError, "receipt must be Boolean" unless [true, false].include?(receipt)
      return id_format(kind) unless receipt

      kinds = kind == :session ? %i[session window pane] : %i[window pane]
      kinds.map { |child| id_format(child) }.join
    end

    def create_entity(kind, arguments, receipt: false, **options)
      result = execute_typed(arguments, **options)
      kinds = receipt ? (kind == :session ? %i[session window pane] : %i[window pane]) : [kind]
      rows = Internal::Metadata.decode(result.stdout, fields: kinds.length, max_rows: 1)
      unless rows.length == 1
        raise ProtocolError.new(
                "tmux did not return the created #{kind} ID",
                delivery: :observed,
                phase: :decode
              )
      end

      entities = kinds.zip(rows.first).to_h { |child, id| [child, build_entity(child, id)] }
      return entities.fetch(kind) unless receipt

      CreationReceipt.__send__(
        :new,
        entity: entities.fetch(kind),
        window: entities.fetch(:window),
        pane: entities.fetch(:pane),
        result: result
      )
    end

    def list_entities(kind, options, global: false, timeout: 5.0, cancel: nil)
      budget = operation_budget(timeout, cancel)
      result = execute_typed(["list-#{kind}s", *options, "-F", id_format(kind)], **budget.options)
      entities =
        Internal::Metadata
          .decode(result.stdout, fields: 1)
          .map { |row| build_entity(kind, row.first) }
      entities = entities.uniq.sort_by { |entity| entity.id[1..].to_i } if global
      entities.freeze
    rescue CommandError => error
      # Even with -a, tmux requires a current target for windows and panes.
      raise unless global && kind != :session && error.result.stderr == "no current target\n"
      raise unless list_sessions(**budget.options).empty?

      [].freeze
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

    def create_window(
      ref,
      name:,
      command:,
      index: nil,
      cwd: nil,
      environment: {},
      focus: false,
      receipt: false,
      timeout: 5.0,
      cancel: nil
    )
      budget = operation_budget(timeout, cancel)
      unless index.nil? || (index.is_a?(Integer) && index.between?(0, (1 << 31) - 1))
        raise ArgumentError, "index must be a nonnegative 32-bit Integer"
      end
      raise ArgumentError, "focus must be boolean" unless [true, false].include?(focus)

      destination = target(ref, :session)
      destination += ":#{index}" unless index.nil?
      arguments = [
        "new-window",
        *(focus ? [] : ["-d"]),
        "-P",
        "-F",
        creation_format(:window, receipt),
        "-t",
        destination
      ]
      arguments.concat(["-n", literal_name(name)]) unless name.nil?
      arguments.concat(creation_options(cwd: cwd, environment: environment))
      create_entity(
        :window,
        arguments + creation_command(command),
        receipt: receipt,
        **budget.options
      )
    end

    def split_window(
      ref,
      direction:,
      command:,
      size: nil,
      cwd: nil,
      environment: {},
      focus: false,
      timeout: 5.0,
      cancel: nil
    )
      budget = operation_budget(timeout, cancel)
      flag =
        { horizontal: "-h", vertical: "-v" }.fetch(direction) do
          raise ArgumentError, "direction must be :horizontal or :vertical"
        end
      unless size.nil? || (size.is_a?(Integer) && size.between?(1, (1 << 31) - 1)) ||
               (size.is_a?(String) && size.match?(/\A(?:[1-9][0-9]?|100)%\z/))
        raise ArgumentError, "size must be positive cells or a percentage from 1% to 100%"
      end
      raise ArgumentError, "focus must be boolean" unless [true, false].include?(focus)
      unless ref.is_a?(EntityRef) && %i[window pane].include?(ref.kind)
        raise ArgumentError, "split target must be a window or pane ref"
      end

      arguments = [
        "split-window",
        *(focus ? [] : ["-d"]),
        flag,
        "-P",
        "-F",
        id_format(:pane),
        "-t",
        target(ref, ref.kind)
      ]
      arguments.concat(["-l", size.to_s]) if size
      arguments.concat(creation_options(cwd: cwd, environment: environment))
      create_entity(:pane, arguments + creation_command(command), **budget.options)
    end
  end
end
