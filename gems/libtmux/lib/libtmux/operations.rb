# frozen_string_literal: true

require_relative "options"

module LibTmux
  # Metadata for a named tmux paste buffer returned by {Server#list_buffers}.
  BufferInfo = Data.define(:name, :size) do
    private_class_method :new, :[]

    def inspect
      "#<#{self.class} size=#{size}>"
    end
  end

  # Metadata for an attached tmux client returned by {Server#list_clients}.
  ClientInfo = Data.define(:name, :pid, :created, :tty, :session_id, :control) do
    private_class_method :new, :[]

    def control? = control

    def inspect
      "#<#{self.class} pid=#{pid} session_id=#{session_id.inspect} control=#{control}>"
    end
  end

  class Server
    def options(scope: :server)
      Options.__send__(:new, self, scope: scope)
    end

    def hooks(scope: :session)
      raise ArgumentError, "hooks use session or window scope" unless [:session, :window].include?(scope)

      Hooks.__send__(:new, self, scope: scope)
    end

    # Formats are intentionally executable tmux formats, not literal text.
    def display(format, target: nil, timeout: 5.0, cancel: nil, &block)
      reject_block!(:display, block)
      resolved = target.nil? ? nil : coerce_ref(target)
      return window_link(resolved).display(format, timeout: timeout, cancel: cancel) if resolved&.kind == :window_link

      args = ["display-message", "-p"]
      if resolved
        id = self.target(resolved, resolved.kind)
        args.concat(["-t", id])
        raise ArgumentError, "format must be a String" unless format.is_a?(String)

        # display-message accepts a missing -t target; bind its returned context
        # in this same command instead of accepting an empty fallback format.
        format = id_format(resolved.kind) + format
      end
      result = execute_typed([*args, "--", format], timeout: timeout, cancel: cancel)
      return result unless resolved

      prefix = "#{id.bytesize}:#{id}"
      unless result.stdout.start_with?(prefix)
        raise TargetNotFoundError.new("display target no longer exists", phase: :command, delivery: :observed)
      end
      CommandResult.new(stdout: result.stdout.byteslice(prefix.bytesize..), stderr: result.stderr,
        status: result.status, elapsed_seconds: result.elapsed_seconds, pid: result.pid, argv: result.argv)
    end

    def source_file(path, timeout: 5.0, cancel: nil)
      execute_typed(["source-file", "--", path], timeout: timeout, cancel: cancel)
    end

    # Retiring the client cannot remove a dispatched waiter from tmux's queue.
    def wait_for(channel, action: :wait, timeout: 5.0, cancel: nil)
      flag = {wait: nil, signal: "-S", lock: "-L", unlock: "-U"}.fetch(action) do
        raise ArgumentError, "action must be :wait, :signal, :lock or :unlock"
      end
      execute_typed(["wait-for", *[flag].compact, "--", channel], timeout: timeout, cancel: cancel)
    end

    # Load binary data into a named paste buffer, replacing any existing bytes.
    # Use {#delete_buffer} for removal on tmux 3.4 and newer.
    # @raise [UnsupportedFeatureError] if data has zero bytes
    def write_buffer(name:, data:, timeout: 5.0, cancel: nil, &block)
      reject_block!(:write_buffer, block)
      if data.is_a?(String) && data.empty?
        raise UnsupportedFeatureError.new("tmux cannot write a zero-byte buffer", phase: :admission)
      end

      execute_typed(["load-buffer", "-b", name, "--", "-"], input: data, timeout: timeout, cancel: cancel)
    end

    def read_buffer(name, timeout: 5.0, cancel: nil, &block)
      reject_block!(:read_buffer, block)
      execute_typed(["save-buffer", "-b", name, "--", "-"], timeout: timeout, cancel: cancel)
    end

    def delete_buffer(name, timeout: 5.0, cancel: nil, &block)
      reject_block!(:delete_buffer, block)
      execute_typed(["delete-buffer", "-b", name], timeout: timeout, cancel: cancel)
    end

    def list_buffers(timeout: 5.0, cancel: nil, &block)
      reject_block!(:list_buffers, block)
      result = execute_typed(["list-buffers", "-F", metadata_format(%w[buffer_name buffer_size])], timeout: timeout, cancel: cancel)
      Internal::Metadata.decode(result.stdout, fields: 2, quoted: true).map do |name, size|
        BufferInfo.__send__(:new, name: name, size: decode_integer(size, "buffer size"))
      end.freeze
    end

    def list_window_links(timeout: 5.0, cancel: nil, &block)
      reject_block!(:list_window_links, block)
      acquire_links(["-a"], timeout: timeout, cancel: cancel)
    end

    def window_link(ref)
      resolve(ref, :window_link)
    end

    def set_environment(name, value, hidden: false, timeout: 5.0, cancel: nil, &block)
      reject_block!(:set_environment, block)
      mutate_environment(["-g"], name, value, hidden: hidden, timeout: timeout, cancel: cancel)
    end

    def environment(name, hidden: false, timeout: 5.0, cancel: nil, &block)
      reject_block!(:environment, block)
      read_environment(["-g"], name, hidden: hidden, timeout: timeout, cancel: cancel)
    end

    def unset_environment(name, timeout: 5.0, cancel: nil, &block)
      reject_block!(:unset_environment, block)
      execute_typed(["set-environment", "-g", "-u", "--", environment_name(name)], timeout: timeout, cancel: cancel)
    end

    def list_clients(timeout: 5.0, cancel: nil, &block)
      reject_block!(:list_clients, block)
      fields = %w[client_name client_pid client_created client_tty session_id client_control_mode]
      result = execute_typed(["list-clients", "-F", metadata_format(fields)], timeout: timeout, cancel: cancel)
      Internal::Metadata.decode(result.stdout, fields: fields.length, quoted: true).map do |name, pid, created, tty, session_id, control|
        unless ["0", "1"].include?(control)
          raise FieldDecodeError.new("client control mode is malformed", phase: :decode, delivery: :observed)
        end
        ClientInfo.__send__(:new, name: name, pid: decode_integer(pid, "client PID"),
          created: decode_integer(created, "client creation time"),
          tty: tty.empty? ? nil : tty, session_id: session_id.empty? ? nil : session_id, control: control == "1")
      end.freeze
    end

    private

    # The format guard and nonwaiting mutation run within one tmux queue turn.
    # Resolve configured aliases first; concurrent alias reconfiguration is not
    # a supported coordination mechanism for these guarded operations.
    def execute_link(refs, command, arguments, timeout: 5.0, cancel: nil, budget: nil)
      budget ||= operation_budget(timeout, cancel)
      refs.each { |ref| target(ref, :window_link) }
      names = builtin_spellings("if-shell", "display-message", command, budget: budget)
      marker = "libtmux-missing-#{SecureRandom.hex(16)}"
      failure = tmux_command([names.fetch("display-message"), "-p", "--", marker])
      body = tmux_command([names.fetch(command), *arguments])
      refs.reverse_each do |ref|
        guard = "\#{&&:\#{==:\#{session_id},#{ref.session_id}},\#{&&:\#{==:\#{window_index},#{ref.index}},\#{==:\#{window_id},#{ref.id}}}}"
        body = tmux_command([names.fetch("if-shell"), "-F", "-t", "#{ref.session_id}:#{ref.index}", guard, body, failure])
      end
      # One command string is parsed by tmux; it never passes through a shell.
      result = execute_typed([names.fetch("if-shell"), "-F", "1", body], **budget.options)
      if result.stdout == "#{marker}\n"
        raise TargetNotFoundError.new("window link was removed or replaced", phase: :command, delivery: :observed)
      end
      result
    end

    def builtin_spellings(*commands, budget:)
      inventory = options(scope: :server).list(name: "command-alias", **budget.options)
      unless !inventory.empty? && inventory.all? { |option| option.name == "command-alias" && option.array? }
        raise UnsupportedFeatureError.new("tmux command alias inventory is unavailable", phase: :admission)
      end
      aliases = inventory.filter_map do |option|
        option.raw.split("=", 2).first if option.present?
      end
      result = execute_typed(["list-commands", "-F", metadata_format(%w[command_list_name command_list_alias])], **budget.options)
      catalog = Internal::Metadata.decode(result.stdout, fields: 2, quoted: true).to_h
      commands.uniq.to_h do |name|
        candidates = [name, catalog[name], *(1...name.length).map { |length| name[0, length] }.reverse].compact
        spelling = candidates.find do |candidate|
          next false if aliases.include?(candidate)

          exact_alias = catalog.find { |_key, value| value == candidate }&.first
          matching = exact_alias ? [exact_alias] : catalog.keys.select { |key| key.start_with?(candidate) }
          matching == [name] || candidate == name
        end
        raise UnsupportedFeatureError.new("all builtin spellings of #{name} are aliased", phase: :admission) unless spelling

        [name, spelling]
      end
    end

    def kill_session_with_windows(ref, expected, expected_panes, timeout:, cancel:)
      budget = operation_budget(timeout, cancel)
      id = target(ref, :session)
      unless expected.is_a?(Array) && expected.length <= 1024
        raise ArgumentError, "expected_windows must be an Array of at most 1024 window references"
      end
      unless expected_panes.is_a?(Array) && expected_panes.length <= 4096
        raise ArgumentError, "expected_panes must be an Array of at most 4096 pane references"
      end
      ids = expected.map { |window| target(window, :window) }.uniq
      pane_ids = expected_panes.map { |pane| target(pane, :pane) }.uniq
      names = builtin_spellings("if-shell", "display-message", "kill-session", budget: budget)
      allowed = ids.empty? ? "0" : "\#{m/r:^(#{ids.join("|")})$,\#{window_id}}"
      allowed_panes = pane_ids.empty? ? "0" : "\#{m/r:^(#{pane_ids.join("|")})$,\#{pane_id}}"
      guard = "\#{&&:\#{==:\#{session_id},#{id}},\#{==:\#{W:\#{?#{allowed},,w}\#{P:\#{?#{allowed_panes},,p}}},}}"
      marker = "libtmux-membership-#{SecureRandom.hex(16)}"
      failure = tmux_command([names.fetch("display-message"), "-p", "--", marker])
      body = tmux_command([names.fetch("kill-session"), "-t", id])
      result = execute_typed([names.fetch("if-shell"), "-F", "-t", id, guard, body, failure], **budget.options)
      if result.stdout == "#{marker}\n"
        raise TargetNotFoundError.new("session contains windows or panes outside the expected ownership sets", phase: :command, delivery: :observed)
      end
      result
    end

    def tmux_command(arguments) = Internal::ServerOps.tmux_command(arguments)
    def metadata_format(fields) = Internal::ServerOps.metadata_format(fields)
    def decode_integer(value, label) = Internal::ServerOps.decode_integer(value, label)
    def require_command_flag(command, flag, budget:) = Internal::ServerOps.require_command_flag(self, command, flag, budget: budget)

    def acquire_links(flags, timeout: 5.0, cancel: nil)
      result = execute_typed(["list-windows", *flags, "-F", metadata_format(%w[session_id window_index window_id])], timeout: timeout, cancel: cancel)
      Internal::Metadata.decode(result.stdout, fields: 3, quoted: true).map do |session_id, index, id|
        ref = EntityRef.__send__(:new, binding_key: @pin.key, kind: :window_link, id: id,
          session_id: session_id, index: decode_integer(index, "window index"))
        WindowLink.__send__(:new, self, ref)
      end.sort_by { |link| [link.ref.session_id[1..].to_i, link.index] }.freeze
    end

    def environment_name(name) = Internal::ServerOps.environment_name(name)

    def mutate_environment(flags, name, value, hidden:, timeout: 5.0, cancel: nil)
      Internal::ServerOps.mutate_environment(self, flags, name, value, hidden: hidden, timeout: timeout, cancel: cancel)
    end

    def read_environment(flags, name, hidden:, timeout: 5.0, cancel: nil)
      Internal::ServerOps.read_environment(self, flags, name, hidden: hidden, timeout: timeout, cancel: cancel)
    end
  end

  class Entity
    def options
      Options.__send__(:new, server, ref: ref)
    end

    def hooks
      Hooks.__send__(:new, server, ref: ref)
    end

    def display(format, timeout: 5.0, cancel: nil)
      server.display(format, target: ref, timeout: timeout, cancel: cancel)
    end
  end

  class Session
    # Both allowlists are required for guarded deletion of a changing topology.
    def kill(expected_windows: nil, expected_panes: nil, timeout: 5.0, cancel: nil)
      return super(timeout: timeout, cancel: cancel) if expected_windows.nil? && expected_panes.nil?

      Internal::ServerOps.kill_session_with_windows(server, ref, expected_windows, expected_panes, timeout: timeout, cancel: cancel)
    end

    def rename(name, timeout: 5.0, cancel: nil)
      Internal::ServerOps.execute_typed(server, ["rename-session", "-t", target, "--", Internal::ServerOps.literal_name(name, Internal::ServerOps.tmux_release(server))], timeout: timeout, cancel: cancel)
    end

    def list_window_links(timeout: 5.0, cancel: nil)
      Internal::ServerOps.acquire_links(server, ["-t", target], timeout: timeout, cancel: cancel)
    end

    def link_window(window, index:, timeout: 5.0, cancel: nil)
      raise ArgumentError, "index must be a nonnegative Integer" unless index.is_a?(Integer) && index >= 0

      source = Internal::ServerOps.target(server, window, :window)
      Internal::ServerOps.execute_typed(server, ["link-window", "-d", "-s", source, "-t", "#{target}:#{index}"], timeout: timeout, cancel: cancel)
    end

    def set_environment(name, value, hidden: false, timeout: 5.0, cancel: nil, &block)
      Internal::ServerOps.reject_block!(:set_environment, block)
      Internal::ServerOps.mutate_environment(server, ["-t", target], name, value, hidden: hidden, timeout: timeout, cancel: cancel)
    end

    def environment(name, hidden: false, timeout: 5.0, cancel: nil, &block)
      Internal::ServerOps.reject_block!(:environment, block)
      Internal::ServerOps.read_environment(server, ["-t", target], name, hidden: hidden, timeout: timeout, cancel: cancel)
    end

    def unset_environment(name, timeout: 5.0, cancel: nil, &block)
      Internal::ServerOps.reject_block!(:unset_environment, block)
      Internal::ServerOps.execute_typed(server, ["set-environment", "-t", target, "-u", "--", Internal::ServerOps.environment_name(name)], timeout: timeout, cancel: cancel)
    end
  end

  class Window
    def rename(name, timeout: 5.0, cancel: nil)
      Internal::ServerOps.execute_typed(server, ["rename-window", "-t", target, "--", Internal::ServerOps.literal_name(name, Internal::ServerOps.tmux_release(server))], timeout: timeout, cancel: cancel)
    end

    def respawn(command:, kill: false, cwd: nil, environment: {}, timeout: 5.0, cancel: nil)
      budget = Internal::ServerOps.server_budget(server, timeout, cancel)
      args = ["respawn-window", "-t", target, *(kill ? ["-k"] : [])]
      args.concat(Internal::ServerOps.creation_options(cwd: cwd, environment: environment))
      Internal::ServerOps.execute_typed(server, [*args, "--", *Internal::ServerOps.pane_command(command)], **budget.options)
    end

    def resize(width: nil, height: nil, timeout: 5.0, cancel: nil)
      dimensions = {"-x" => width, "-y" => height}.flat_map do |flag, value|
        next [] if value.nil?
        raise ArgumentError, "dimensions must be positive Integers" unless value.is_a?(Integer) && value.positive?

        [flag, value.to_s]
      end
      raise ArgumentError, "provide width or height" if dimensions.empty?

      Internal::ServerOps.execute_typed(server, ["resize-window", "-t", target, *dimensions], timeout: timeout, cancel: cancel)
    end
  end

  class Pane
    def select(timeout: 5.0, cancel: nil)
      Internal::ServerOps.execute_typed(server, ["select-pane", "-t", target], timeout: timeout, cancel: cancel)
    end

    def resize(width: nil, height: nil, direction: nil, amount: 1, zoom: false, timeout: 5.0, cancel: nil)
      args = ["resize-pane", "-t", target]
      {"-x" => width, "-y" => height}.each do |flag, value|
        next if value.nil?
        raise ArgumentError, "dimensions must be positive Integers" unless value.is_a?(Integer) && value.positive?

        args.concat([flag, value.to_s])
      end
      if direction
        flag = {left: "-L", right: "-R", up: "-U", down: "-D"}.fetch(direction) { raise ArgumentError, "invalid resize direction" }
        raise ArgumentError, "amount must be a positive Integer" unless amount.is_a?(Integer) && amount.positive?

        args.concat([flag, amount.to_s])
      end
      args << "-Z" if zoom
      Internal::ServerOps.execute_typed(server, args, timeout: timeout, cancel: cancel)
    end

    def swap(other, timeout: 5.0, cancel: nil)
      Internal::ServerOps.execute_typed(server, ["swap-pane", "-d", "-s", target, "-t", Internal::ServerOps.target(server, other, :pane)], timeout: timeout, cancel: cancel)
    end

    def join(other, direction:, before: false, timeout: 5.0, cancel: nil)
      reposition("join-pane", other, direction: direction, before: before, timeout: timeout, cancel: cancel)
    end

    def move(other, direction:, before: false, timeout: 5.0, cancel: nil)
      reposition("move-pane", other, direction: direction, before: before, timeout: timeout, cancel: cancel)
    end

    # Exact tmux 3.7 ignores -n on break-pane and crashes without it, so the
    # name is applied again afterwards. Before 3.6 a sole pane's break prints
    # no ID, so the window is read back from the pane.
    def break_out(session:, name:, timeout: 5.0, cancel: nil)
      budget = Internal::ServerOps.server_budget(server, timeout, cancel)
      destination = Internal::ServerOps.target(server, session, :session)
      literal = Internal::ServerOps.literal_name(name, Internal::ServerOps.tmux_release(server))
      repaired = Internal::Capabilities.workaround("break-pane-misnames-windows").applies?(Internal::ServerOps.tmux_release(server))
      result = Internal::ServerOps.execute_typed(server, ["break-pane", "-d", "-P", "-F", Internal::ServerOps.id_format(:window),
        "-s", target, "-t", "#{destination}:", "-n", literal], repaired_break: repaired, **budget.options)
      id = result.stdout.empty? ? nil : result.stdout
      if id.nil?
        located = Internal::ServerOps.execute_typed(server, ["list-panes", "-t", target, "-F", Internal::ServerOps.id_format(:window)],
          **budget.options)
        id = located.stdout.lines.first.to_s
      end
      rows = Internal::Metadata.decode(id, fields: 1, max_rows: 1)
      raise ProtocolError.new("tmux did not return the broken-out window ID", delivery: :observed, phase: :decode) unless rows.length == 1

      window = Internal::ServerOps.build_entity(server, :window, rows.first.first)
      if repaired
        Internal::ServerOps.execute_typed(server, ["rename-window", "-t", window.id, "--", literal], **budget.options)
      end
      window
    end

    def respawn(command:, kill: false, cwd: nil, environment: {}, timeout: 5.0, cancel: nil)
      budget = Internal::ServerOps.server_budget(server, timeout, cancel)
      args = ["respawn-pane", "-t", target, *(kill ? ["-k"] : [])]
      args.concat(Internal::ServerOps.creation_options(cwd: cwd, environment: environment))
      Internal::ServerOps.execute_typed(server, [*args, "--", *Internal::ServerOps.pane_command(command)], **budget.options)
    end

    def paste(buffer:, delete: false, bracketed: false, separator: nil, timeout: 5.0, cancel: nil)
      args = ["paste-buffer", "-t", target, "-b", buffer]
      args << "-d" if delete
      args << "-p" if bracketed
      args.concat(["-s", separator]) if separator
      Internal::ServerOps.execute_typed(server, args, timeout: timeout, cancel: cancel)
    end

    # The shell command and its format expansion are explicitly requested here.
    # only_if_closed follows tmux -o: an existing pipe is closed, not retained.
    def pipe(shell_command: nil, input: false, output: true, only_if_closed: false, timeout: 5.0, cancel: nil)
      if shell_command && !input && !output
        raise ArgumentError, "a pipe command requires input or output"
      end
      args = ["pipe-pane", "-t", target]
      args << "-I" if input
      args << "-O" if output
      args << "-o" if only_if_closed
      args.concat(["--", shell_command]) if shell_command
      Internal::ServerOps.execute_typed(server, args, timeout: timeout, cancel: cancel)
    end

    def copy_mode(scroll_up: false, exit_on_bottom: false, mouse_drag: false, cancel_mode: false, page_down: false, source: nil, timeout: 5.0, cancel: nil)
      budget = Internal::ServerOps.server_budget(server, timeout, cancel)
      args = ["copy-mode", "-t", target]
      {"u" => scroll_up, "e" => exit_on_bottom, "M" => mouse_drag, "q" => cancel_mode, "d" => page_down}.each do |flag, enabled|
        next unless enabled

        Internal::ServerOps.require_command_flag(server, "copy-mode", flag, budget: budget)
        args << "-#{flag}"
      end
      if source
        Internal::ServerOps.require_command_flag(server, "copy-mode", "s", budget: budget)
        args.concat(["-s", Internal::ServerOps.target(server, source, :pane)])
      end
      Internal::ServerOps.execute_typed(server, args, **budget.options)
    end

    def copy_command(command, *arguments, timeout: 5.0, cancel: nil)
      Internal::ServerOps.execute_typed(server, ["send-keys", "-X", "-t", target, "--", command, *arguments], timeout: timeout, cancel: cancel)
    end

    private

    def reposition(command, other, direction:, before:, timeout:, cancel:)
      flag = {horizontal: "-h", vertical: "-v"}.fetch(direction) { raise ArgumentError, "invalid split direction" }
      args = [command, "-d", flag, "-s", target, "-t", Internal::ServerOps.target(server, other, :pane)]
      args << "-b" if before
      Internal::ServerOps.execute_typed(server, args, timeout: timeout, cancel: cancel)
    end
  end
end
