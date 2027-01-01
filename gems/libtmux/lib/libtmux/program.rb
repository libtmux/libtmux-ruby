# frozen_string_literal: true

require "fileutils"
require "io/wait"
require "socket"
require "tmpdir"
require "rbconfig"

module LibTmux
  # Start literal argv in a terminal on a new private server or a supplied server.
  def self.start_program(argv, **options, &block)
    Program.__send__(:start_with, nil, argv, **options, &block)
  end

  # Start a private program, await completion, and close the program.
  def self.run_program(argv, **options)
    Program.__send__(:run_with, self, argv, **options)
  end

  # A terminal program tied to one process generation on a bound daemon.
  # Use the block form for automatic cleanup, or explicitly close the owner.
  class Program
    # The pane's current geometry exceeds the owned screen limits.
    class ScreenGeometryError < CapacityError; end

    # A UTF-8 capture of the retained rows. Truncation records dropped rows and
    # bytes over the byte cap.
    class Screen
      attr_reader :text

      def initialize(text, truncated)
        @text, @truncated = text.freeze, truncated
        freeze
      end
      private_class_method :new

      def truncated?
        @truncated
      end

      def inspect
        "#<#{self.class} bytes=#{text.bytesize} truncated=#{truncated?}>"
      end
    end

    # A completed process and the retained terminal screen, including history.
    # The screen also counts as truncated when its last output can be missing.
    class Result
      attr_reader :exit_status, :signal, :screen

      def initialize(exit_status, signal, capture)
        @exit_status, @signal, @screen = exit_status, signal, capture.text
        @screen_truncated = capture.truncated?
        freeze
      end
      private_class_method :new

      def screen_truncated?
        @screen_truncated
      end

      def inspect
        "#<#{self.class} exit_status=#{exit_status.inspect} signal=#{signal.inspect} screen_bytes=#{screen.bytesize}>"
      end
    end

    HISTORY_LINES = 100
    SCREEN_BYTES = 65_536
    MAX_WIDTH = 256
    MAX_HEIGHT = 100
    # Room for the line after a capture and for what a user's hook prints there.
    TRAILER_BYTES = 4096
    # A tmux grid cell holds up to 32 UTF-8 bytes, including combining marks.
    SCREEN_TAIL = {retain: SCREEN_BYTES + 1 + TRAILER_BYTES,
                   read: (MAX_HEIGHT + HISTORY_LINES) * (MAX_WIDTH * 32 + 1) + TRAILER_BYTES}.freeze
    CHILD = File.expand_path("../../libexec/program_child.rb", __dir__)
    # Seconds that tmux gets to parse the supervisor's title after the exit.
    TITLE_GRACE = 1.0
    # Seconds that a helper and tmux get to end a pane by themselves.
    EXIT_GRACE = 0.5
    # Seconds that a user's pipe-pane command gets to read a program's output.
    PIPE_GRACE = 30.0
    RUBY_VARIABLE = /\ARUBY/
    private_constant :HISTORY_LINES, :TRAILER_BYTES, :SCREEN_TAIL, :CHILD, :TITLE_GRACE, :EXIT_GRACE, :PIPE_GRACE, :RUBY_VARIABLE

    def self.run_with(factory, argv, timeout: 5.0, cancel: nil, **options)
      budget = Internal::ServerOps.operation_budget(timeout, cancel)
      factory.start_program(argv, **options, **budget.options) do |program|
        program.__send__(:run_budget=, budget)
        program.wait(**budget.options)
      end
    end
    private_class_method :run_with

    def self.start_with(adapter, argv, server: nil, executable: "tmux", cwd: nil, environment: {}, width: 80, height: 24,
      timeout: 5.0, cancel: nil, history_lines: HISTORY_LINES)
      validate_size(width, height)
      raise ArgumentError, "server must be a LibTmux::Server" unless server.nil? || server.is_a?(Server)
      unless history_lines.is_a?(Integer) && (0..HISTORY_LINES).cover?(history_lines)
        raise ArgumentError, "history_lines must be between 0 and #{HISTORY_LINES}"
      end
      budget = Internal::ServerOps.operation_budget(timeout, cancel)
      owned = Server.start(executable: executable, **budget.options) unless server
      source = server || owned
      scope = adapter&.call(source)
      source = scope.server if scope
      source.__send__(:require_program_support, **budget.options)

      program = new(owned, scope, source, history_lines)
      program.__send__(:launch, argv, cwd, environment, width, height, budget)
      return program unless block_given?

      yield program
    rescue Exception => failure
      raise
    ensure
      if (program || owned || scope) && (failure || block_given?)
        begin
          program ? program.close : close_owned(scope, owned)
        rescue Exception => cleanup
          raise unless failure

          attach_cleanup(failure, cleanup)
        end
      end
    end
    private_class_method :start_with

    def self.validate_size(width, height)
      unless [width, height].zip([MAX_WIDTH, MAX_HEIGHT]).all? { |value, limit| value.is_a?(Integer) && (1..limit).cover?(value) }
        raise ArgumentError, "geometry must fit #{MAX_WIDTH} columns by #{MAX_HEIGHT} rows"
      end
    end
    private_class_method :validate_size

    def self.close_owned(scope, owned)
      failure = nil
      begin
        scope&.close
      rescue Exception => error
        failure = error
      ensure
        begin
          owned&.close
        rescue Exception => cleanup
          attach_cleanup(failure, cleanup)
          failure ||= cleanup
        end
      end
      raise failure if failure
    end
    private_class_method :close_owned

    def self.attach_cleanup(failure, cleanup)
      return unless failure.is_a?(Error)

      details = ["program cleanup failed (#{cleanup.class})"]
      details.concat(cleanup.cleanup_errors) if cleanup.is_a?(Error)
      failure.__send__(:attach_cleanup_errors, details)
    end
    private_class_method :attach_cleanup

    def initialize(owned, scope, server, history_lines)
      @history_lines = history_lines
      @close_lock = Mutex.new
      @owned, @scope, @server = owned, scope, server
      @result_lock = Mutex.new
      @status_bytes = +"".b
      @creator = Process.pid
    end
    private_class_method :new

    # Each wait has its own deadline. All successful waits return the same result.
    def wait(timeout: 5.0, cancel: nil)
      ensure_open
      budget = Internal::ServerOps.server_budget(@server, timeout, cancel)
      patience = nil
      loop do
        options = budget.options
        result = @result_lock.synchronize { @result }
        return result if result

        # Also check identity while the worker is running, so a respawn has
        # a definite outcome even if its predecessor never reported an exit.
        begin
          title = pane_title(**options)
        rescue TargetNotFoundError
          begin
            # Only a supervisor that was killed ends without a report.
            read_status
          rescue ClosedError
            # Reported below, with what this request says about its delivery.
          end
          raise
        end
        # The exit is final. The title only says that tmux parsed the output
        # before it, and another title or a suspended terminal can hide it.
        if (status = read_status)
          patience ||= [@reported_at + TITLE_GRACE, Internal::ServerOps.monotonic + budget.options.fetch(:timeout) / 2].min
        end
        parsed = title == @final_title
        if status && (parsed || Internal::ServerOps.monotonic >= patience)
          capture = capture_screen(**budget.options)
          capture = Screen.__send__(:new, capture.text, true) unless parsed
          result = Result.__send__(:new, *status, capture)
          budget.options
          return @result_lock.synchronize { @result ||= result }
        end
        remaining = budget.options.fetch(:timeout)
        pause = [remaining, 0.02].min
        cancel ? cancel.reader.wait_readable(pause) : sleep(pause)
      end
    rescue TargetNotFoundError, Cancelled, DeadlineExceeded => error
      # A close on another thread or task retires the pane under this waiter,
      # and cancels its client when the program owns the daemon or the scope.
      # On a busy machine, that client can miss the time it has to end.
      raise unless @result_lock.synchronize { @closing }
      # An end that the caller's own token, task or deadline caused stays as it is.
      raise if error.is_a?(Cancelled) && (cancel&.cancelled? || error.__send__(:caller_task?))
      raise if error.is_a?(DeadlineExceeded) && (cancel&.cancelled? || budget.expired?)

      raise ClosedError.new("program is closing", phase: :retire, delivery: error.delivery, cleanup_errors: error.cleanup_errors)
    end

    # Capture screen and bounded scrollback as UTF-8 text.
    def screen(timeout: 5.0, cancel: nil)
      capture_screen(timeout: timeout, cancel: cancel).text
    end

    # Capture the current screen and whether rows or bytes were dropped.
    def capture_screen(timeout: 5.0, cancel: nil)
      ensure_open
      text, dropped = capture_within_geometry(timeout: timeout, cancel: cancel)
      offset = [text.bytesize - SCREEN_BYTES, 0].max
      tail = text.byteslice(offset..).force_encoding(Encoding::UTF_8).scrub("")
      Screen.__send__(:new, tail, dropped || offset.positive?)
    end

    def send_text(text, enter: false, timeout: 5.0, cancel: nil)
      ensure_open
      raise ArgumentError, "text must be a String" unless text.is_a?(String)
      raise ArgumentError, "enter must be Boolean" unless [true, false].include?(enter)

      if enter
        budget = Internal::ServerOps.server_budget(@server, timeout, cancel)
        yes = "#{Internal::ServerOps.tmux_command([@names.fetch("send-keys"), "-l", "-t", @pane.id, "--", text])} ; #{Internal::ServerOps.tmux_command([@names.fetch("send-keys"), "-t", @pane.id, "--", "Enter"])}"
        return guarded_command(yes, **budget.options)
      end

      guarded("send-keys", ["-l", "-t", @pane.id, "--", text], timeout: timeout, cancel: cancel)
    end

    def send_line(text, timeout: 5.0, cancel: nil)
      send_text(text, enter: true, timeout: timeout, cancel: cancel)
    end

    def send_keys(*keys, timeout: 5.0, cancel: nil)
      ensure_open
      raise ArgumentError, "provide at least one key name" if keys.empty?
      guarded("send-keys", ["-t", @pane.id, "--", *keys], timeout: timeout, cancel: cancel)
    end

    def resize(width:, height:, timeout: 5.0, cancel: nil)
      ensure_open
      self.class.__send__(:validate_size, width, height)
      guarded("resize-window", ["-t", @window.id, "-x", width.to_s, "-y", height.to_s],
        window: @window.id, timeout: timeout, cancel: cancel)
    end

    def close
      if @creator != Process.pid
        # Only release descriptor copies inherited by this fork.
        close_sockets
        @closed = true
        return nil
      end
      @close_lock.synchronize do
        return nil if @closed
        @scope&.__send__(:ensure_owner)
        @server.__send__(:ensure_owner)
        @result_lock.synchronize { @closing = true }
        begin
          retire_borrowed_panes unless @owned
        ensure
          close_sockets
          begin
            FileUtils.remove_entry_secure(@directory) if @directory
          rescue Errno::ENOENT
            # The supervisor removes its one-shot directory before launching.
          end
        end
        self.class.__send__(:close_owned, @scope, @owned)
        @closed = true
      end
      nil
    end

    def inspect
      "#<#{self.class} #{@closed ? "closed" : "open"}>"
    end

    private

    attr_writer :run_budget

    # Returns the captured text and whether tmux or the byte limit dropped a part.
    # tmux stops expanding a format after 100 ms and leaves the rest empty, so
    # each part of the reply is checked, and an incomplete one is asked for again.
    def capture_within_geometry(timeout:, cancel:)
      budget = Internal::ServerOps.server_budget(@server, timeout, cancel)
      marker = "libtmux-screen-geometry-#{SecureRandom.hex(12)}"
      fits = "\#{&&:\#{e|<=:\#{pane_width},#{MAX_WIDTH}},\#{e|<=:\#{pane_height},#{MAX_HEIGHT}}}"
      capture = Internal::ServerOps.tmux_command([@names.fetch("capture-pane"), "-p", "-S", (-@history_lines).to_s, "-t", @pane.id])
      report = Internal::ServerOps.tmux_command([@names.fetch("display-message"), "-p", "-t", @pane.id, "--",
        "#{marker}=\#{history_size} \#{pane_width} \#{pane_height}"])
      loop do
        output = guarded("if-shell", ["-F", "-t", @pane.id, fits, "#{capture} ; #{report}", report],
          **budget.options, stdout_tail: SCREEN_TAIL).stdout
        text, _, rest = output.rpartition("#{marker}=")
        next unless (sizes = /\A(\d+) (\d+) (\d+)\n/.match(rest))

        history, width, height = sizes.captures.map { |size| Integer(size, 10) }
        if width > MAX_WIDTH || height > MAX_HEIGHT
          raise ScreenGeometryError.new("Terminal program screen requires at most #{MAX_WIDTH} columns and #{MAX_HEIGHT} rows. " \
            "Restore the pane geometry in tmux and retry.", phase: :admission)
        end
        full = output.bytesize >= SCREEN_TAIL.fetch(:retain)
        # Without its -S value, tmux captures the visible rows only.
        next unless full || text.count("\n") >= height + [history, @history_lines, 1].min

        return [text, full || history > @history_lines]
      end
    end

    def retire_pane
      if @pending_listener
        retire_pending_pane
      elsif @pid
        begin
          release(@peer)
          await_pipe if @exit
        ensure
          retire_guarded_pane(@pane.id, @peer, generation_guard)
        end
      end
    end

    # The guard of this supervisor's pane, also after the supervisor has ended by
    # KILL. tmux 3.8b then has no PID for the pane. A respawn can run the same
    # command again, and that process ends with a status.
    def generation_guard
      ended = "\#{==:\#{pane_pid}/\#{pane_dead_signal},/#{Signal.list.fetch("KILL")}}"
      "\#{&&:\#{||:\#{==:\#{pane_pid},#{@pid}},#{ended}},#{created_here}}"
    end

    # tmux keeps the pane of a program that ended until the command of a user's
    # pipe-pane has read all output. kill-pane would cut off the rest.
    def await_pipe
      run = @run_budget&.options || {}
      budget = Internal::ServerOps.server_budget(@server, [PIPE_GRACE, *run[:timeout]].min, run[:cancel])
      piped = "\#{&&:#{generation_guard},\#{?pane_dead,0,\#{pane_pipe}}}"
      loop do
        options = budget.options
        # A daemon that does not answer gets no longer than for another request.
        options[:timeout] = [options.fetch(:timeout), 5.0].min
        break unless guard_holds?(@pane.id, piped, **options)

        sleep(0.05)
      end
    rescue TargetNotFoundError, DeadlineExceeded
      # The exit is known, so a slow reader does not fail the run.
    end

    # Ends a start that failed. Its command may have given no pane ID, and a hook
    # can have made another pane active, so this finds the pane by its command.
    def retire_pending_pane
      @pending_listener.close
      budget = Internal::ServerOps.server_budget(@server, 3.0, nil)
      # A hook can repeat the command, but only once this pane has its lower ID.
      pane = created_panes(budget).min_by { |id| Integer(id.delete_prefix("%"), 10) }
      retire_guarded_pane(pane, @pending_peer, **budget.options) if pane
    end

    def created_panes(budget)
      marker = "libtmux-created-#{SecureRandom.hex(12)}"
      found = []
      3.times do
        rows = Internal::ServerOps.execute_query(@server, [@names.fetch("list-panes"), "-a", "-F",
          "#{marker}=#{created_here(@pending_title)} \#{pane_id}"], **budget.options).stdout.lines(chomp: true)
        # Other rows are a hook's text or were cut short.
        complete = rows.filter_map { |row| /\A#{marker}=([01]) (%\d+)\z/.match(row)&.captures }
        found |= complete.filter_map { |ours, pane| pane if ours == "1" }
        break if complete.length == rows.length
      end
      found
    end

    def retire_preparation(**options)
      return unless @prepare_pane

      retire_guarded_pane(@prepare_pane, @prepare_peer, **options)
      @prepare_pane = nil
    end

    # tmux removes the pane when its helper ends. A kill-pane client would wait for
    # a user's after-kill-pane hook, and through tmux 3.7c the server dies when such
    # a client goes away and the hook then prints. So no client sends kill-pane.
    def retire_guarded_pane(pane, peer, guard = created_here, timeout: 5.0, cancel: nil)
      release(peer)
      budget = Internal::ServerOps.server_budget(@server, timeout, cancel)
      patience = Internal::ServerOps.monotonic + EXIT_GRACE
      while guard_holds?(pane, guard, **budget.options)
        # It stays with remain-on-exit, or beside a child that goes on writing.
        kill_in_background(pane, guard, **budget.options) if Internal::ServerOps.monotonic >= patience
        sleep([budget.options.fetch(:timeout), 0.01].min)
      end
    rescue TargetNotFoundError
      # The pane is gone, or its daemon is.
    end

    # Ends the connection also for a copy of it that a forked process holds.
    def release(peer)
      peer&.shutdown
    rescue IOError, Errno::ENOTCONN
      # One side has closed it.
    end

    def kill_in_background(pane, guard, **options)
      background = Internal::ServerOps.tmux_command([@names.fetch("run-shell"), "-b", "-C"])
      kill = Internal::ServerOps.tmux_command([@names.fetch("kill-pane"), "-t", pane])
      guarded = Internal::ServerOps.tmux_command([@names.fetch("if-shell"), "-F", "-t", pane, guard, kill])
      # Braces keep run-shell from expanding the guard before its command runs.
      execute_on_pane("if-shell", ["-F", "1", "#{background} { #{guarded} }"], **options)
    end

    def retire_borrowed_panes
      failure = nil
      begin
        retire_preparation(timeout: 2.0)
      rescue Exception => error
        failure = error
      ensure
        begin
          retire_pane unless @pane_retired
          @pane_retired = true
        rescue Exception => cleanup
          raise unless failure

          self.class.__send__(:attach_cleanup, failure, cleanup)
        end
      end
      raise failure if failure
    end

    def close_sockets
      @pending_peer&.close
      @pending_listener&.close
      @prepare_peer&.close
      @peer&.close
    end

    def launch(argv, cwd, environment, width, height, budget)
      Internal::ServerOps.pane_command(argv)
      Internal::ServerOps.creation_options(cwd: cwd, environment: environment)
      if argv.sum { |argument| argument.bytesize + 1 } > 262_144
        raise ArgumentError, "program argv exceeds 256 KiB"
      end
      # Only the helper's command has the key. The nonce is in the session's name,
      # which a user's hook can put into the command of a pane that it opens.
      @key = SecureRandom.hex(16)
      nonce = SecureRandom.hex(12).upcase
      @final_title = "LIBTMUX-FINISHED-#{nonce}"
      temporary_root = (Dir.tmpdir.bytesize <= 40) ? Dir.tmpdir : "/tmp"
      @directory = Dir.mktmpdir("libtmux-ruby-program-", temporary_root)
      write_launch_file("argv", argv)
      @names = Internal::ServerOps.builtin_spellings(@server, "if-shell", "display-message", "set-option", "kill-pane",
        "capture-pane", "send-keys", "resize-window", "list-panes", "run-shell", budget: budget)
      session_name = "program-#{nonce}"
      inherited = ruby_environment(["-g"], budget)
      # A grid created with zero history stays disabled even if the session's
      # history-limit increases. Set the limit before creating the real pane.
      # tmux drops a tenth of a full history at once, and a taller pane takes
      # rows back from it. This limit leaves more than history_lines after both.
      setup, @prepare_peer = open_candidate("prepare", "prepare", budget) do
        # update-environment can copy this process's variables to the session.
        names = inherited.keys | ENV.keys.map(&:b).grep(RUBY_VARIABLE)
        @server.new_session(name: session_name, command: helper(names, "prepare"),
          width: width, height: height, receipt: true, **budget.options)
      end
      @prepare_pane = setup.pane.id
      setup.entity.options.set("history-limit", (@history_lines + MAX_HEIGHT) * 10 / 9 + 1, **budget.options)
      inherited = inherited.merge(ruby_environment(["-t", setup.entity.id], budget)).compact
      # Only the program gets the caller's values. In the pane's environment they
      # would act on the supervisor too, and tmux would replace PATH.
      write_launch_file("environment", inherited.merge(environment).flatten)
      receipt, @peer, @pid = open_candidate("owner", @final_title, budget) do
        setup.entity.new_window(name: "program", command: helper(inherited.keys, @final_title),
          cwd: cwd, focus: true, receipt: true, **budget.options)
      end
      @pane, @window = receipt.pane, receipt.window
      retire_preparation(**budget.options)
      @prepare_peer.close
      guarded("set-option", ["-p", "-t", @pane.id, "allow-set-title", "on"], **budget.options)
      @server.options.set("exit-empty", true, **budget.options) if @owned
      guarded("display-message", ["-p", "-t", @pane.id, "\#{pane_id}"], **budget.options)
      @peer.write("G")
      wait_readable(@peer, budget)
      unless @peer.read_nonblock(1) == "A"
        raise ProtocolError.new("program supervisor did not acknowledge launch", phase: :spawn, delivery: :possibly_sent)
      end
    rescue EOFError, Errno::ECONNRESET, Errno::EPIPE
      raise OutcomeUnknown.new("program supervisor disconnected during launch", phase: :spawn, delivery: :possibly_sent)
    end

    def write_launch_file(name, values)
      File.open(File.join(@directory, name), "wb", 0o600) { |io| io.write(values.map(&:b).join("\0".b)) }
    end

    # Ruby reads its variables before the supervisor's first line, so env drops
    # them here. The supervisor gives them to the application.
    def helper(names, title)
      ["/usr/bin/env", *names.flat_map { |name| ["-u", name] }, RbConfig.ruby, "--disable=rubyopt,gems", CHILD, @directory, title, @key]
    end

    def ruby_environment(flags, budget)
      Internal::ServerOps.list_environment(@server, flags, **budget.options).select { |name, _| name.match?(RUBY_VARIABLE) }
    end

    def open_candidate(name, title, budget)
      path = File.join(@directory, "#{name}.sock")
      @pending_title = title
      @pending_listener = UNIXServer.new(path)
      @pending_peer = @pending_pid = nil
      @handshake = +"".b
      begin
        receipt = yield
      rescue Error => failure
        if failure.delivery == :not_sent
          @pending_listener.close
          @pending_listener = nil
        end
        raise
      end
      claim_pending(budget)
      guarded("set-option", ["-p", "-t", receipt.pane.id, "remain-on-exit", "off"],
        pane: receipt.pane.id, pid: @pending_pid, **budget.options)
      @pending_listener.close
      File.unlink(path)
      @pending_listener = nil
      [receipt, @pending_peer, @pending_pid]
    end

    def claim_pending(budget)
      unless @pending_peer
        wait_readable(@pending_listener, budget)
        @pending_peer = @pending_listener.accept_nonblock
      end
      until @handshake.end_with?("\n")
        wait_readable(@pending_peer, budget)
        @handshake << @pending_peer.read_nonblock(32)
        raise ProtocolError.new("invalid program helper identity", phase: :admission) if @handshake.bytesize > 24
      end
      unless @handshake.match?(/\A[1-9]\d*\n\z/)
        raise ProtocolError.new("invalid program helper PID", phase: :admission)
      end
      @pending_pid = Integer(@handshake, 10)
    end

    def wait_readable(io, budget)
      loop do
        options = budget.options
        timeout = options.fetch(:timeout)
        timeout = [timeout, 0.02].min if options[:cancel]
        if io.wait_readable(timeout)
          budget.options
          return
        end
      end
    end

    def read_status
      @result_lock.synchronize do
        raise ClosedError.new("program is closing", phase: :retire) if @closing
        raise @spawn_error if @spawn_error
        return @exit if @exit
        part = @peer.read_nonblock(48, exception: false)
        return if part == :wait_readable
        raise OutcomeUnknown.new("program supervisor ended before it reported the exit", phase: :command, delivery: :possibly_sent) unless part
        @status_bytes << part
        raise ProtocolError.new("program supervisor sent an oversized result", phase: :decode) if @status_bytes.bytesize > 48
        return unless @status_bytes.end_with?("\n")
        match = /\A(exit|signal|spawn) (\d+)\n\z/.match(@status_bytes)
        raise ProtocolError.new("invalid program supervisor result", phase: :decode) unless match
        value = Integer(match[2], 10)
        if match[1] == "spawn"
          reason = SystemCallError.new(nil, value)
          @spawn_error = TransportError.new("terminal program could not start: #{reason.message} (#{reason.class})",
            phase: :spawn, delivery: :not_sent)
          raise @spawn_error
        end
        @reported_at = Internal::ServerOps.monotonic
        @exit = (match[1] == "exit") ? [value, nil] : [nil, value]
      end
    end

    def pane_title(**options)
      guarded("display-message", ["-p", "-t", @pane.id, "\#{pane_title}"], **options).text[/\A.*/]
    end

    def guarded(command, arguments, pane: @pane.id, pid: @pid, window: nil, **options)
      yes = Internal::ServerOps.tmux_command([@names.fetch(command), *arguments])
      guarded_command(yes, pane: pane, pid: pid, window: window, **options)
    end

    # The whole command of a helper begins with env and ends with its title and
    # the key. In a command that only quotes it, other text comes first.
    def created_here(title = "") = "\#{m:/usr/bin/env *#{title} #{@key},\#{pane_start_command}}"

    def pane_guard(pid, window = nil)
      guard = created_here
      guard = "\#{&&:\#{==:\#{pane_pid},#{pid}},#{guard}}" if pid
      guard = "\#{&&:#{guard},\#{==:\#{window_id},#{window}}}" if window
      guard
    end

    def guarded_command(yes, pane: @pane.id, pid: @pid, window: nil, timeout: 5.0, cancel: nil, **options)
      budget = Internal::ServerOps.server_budget(@server, timeout, cancel)
      guard = pane_guard(pid, window)
      # No tmux has this command, so its error cannot be a hook's text.
      refusal = "libtmux-replaced-#{SecureRandom.hex(12)}"
      loop do
        begin
          return execute_on_pane("if-shell", ["-F", "-t", pane, guard, yes, refusal], **budget.options, **options)
        rescue CommandError => error
          raise unless error.result.stderr.include?(refusal)
        end
        # A guard that tmux cut short reads as false too. Nothing was sent then.
        unless guard_holds?(pane, guard, **budget.options)
          raise TargetNotFoundError.new("terminal program pane changed or lost its supervisor", phase: :command, delivery: :observed)
        end
      end
    end

    # Neither if-shell nor run-shell has a hook of its own, so no user's hook can
    # delay this client.
    def guard_holds?(pane, guard, **options)
      holds = "libtmux-holds-#{SecureRandom.hex(12)}"
      # tmux leaves a format that it cut short empty, so "1" is a whole answer.
      execute_on_pane("if-shell", ["-F", "-t", pane, "\#{?#{guard},0,1}", "", holds], **options)
      false
    rescue CommandError => error
      raise unless error.result.stderr.include?(holds)
      true
    end

    def execute_on_pane(command, arguments, **options)
      Internal::ServerOps.execute_typed(@server, [@names.fetch(command), *arguments], **options)
    rescue CommandError => error
      if (delivery = Internal::TmuxVersion.daemon_loss_delivery(error.result))
        raise TargetNotFoundError.new("the terminal program's tmux daemon stopped", phase: :command, delivery: delivery)
      end
      raise unless error.result.stderr.match?(/\A(?:can't find pane|no current target)/)
      raise TargetNotFoundError.new("terminal program pane is gone", phase: :command, delivery: :observed)
    end

    def ensure_open
      raise ClosedError.new("program is closed", phase: :admission) if @closing || @closed || @creator != Process.pid
      @server.__send__(:with_bound_endpoint) { nil }
    end
  end

  class Server
    # Read the owned-program requirement and support decision from the bound daemon.
    def program_support(timeout: 5.0, cancel: nil)
      identity = bound_daemon_identity(timeout: timeout, cancel: cancel)
      capability = Internal::Capabilities.capability("program-owned")
      identity.merge(binding_key: @pin.key, since: capability.since, supported: capability.available?(@release)).freeze
    end

    def start_program(argv, **options, &block)
      LibTmux.start_program(argv, **options, server: self, &block)
    end

    private

    def require_program_support(**options)
      support = program_support(**options)
      return if support.fetch(:supported)

      raise UnsupportedFeatureError.new("owned terminal programs require tmux #{support.fetch(:since)} or newer",
        phase: :admission, delivery: :not_sent, expected: "program-owned")
    end
  end
end
