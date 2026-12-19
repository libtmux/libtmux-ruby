# frozen_string_literal: true

require "io/wait"
require "libtmux/entity"
require "libtmux/tmux_version"

module LibTmux
  module TextWait
    # The joined screen and whether its first capture matched the needle.
    Result = Data.define(:text, :matched_at_entry) do
      private_class_method :new, :[]
    end
  end

  class Pane
    # Wait for literal text on the visible screen, including wrapped lines.
    # The first read happens immediately. Each read runs the pane's native
    # after-capture-pane hook. Use a distinct reply to avoid matching input echo.
    # @param text [String] nonempty literal text to match on the screen
    # @param interval [Numeric] positive finite pause between polls (default 0.1)
    # @param timeout [Numeric] deadline in seconds (default 5.0)
    # @param cancel [Cancellation, nil] optional cancellation token (default nil)
    # @raise [PaneDied] if the pane or server ends first
    # @raise [DeadlineExceeded] if timeout elapses
    # @raise [Cancelled] if the cancellation token is signaled
    def wait_for_text(text, interval: 0.1, timeout: 5.0, cancel: nil)
      last_text = ""
      unless text.is_a?(String) && !text.empty?
        raise ArgumentError, "text must be a nonempty String"
      end
      unless interval.is_a?(Numeric) && interval.finite? && interval.positive?
        raise ArgumentError, "interval must be positive and finite"
      end

      needle = text.dup.freeze
      budget = server.__send__(:operation_budget, timeout, cancel)
      pane_id = target
      first_read = true
      loop do
        argv, marker = Internal::TmuxVersion.identity_argv(%w[pane_id pane_dead])
        probe = [argv.first, "-t", pane_id, *argv.drop(1)]
        result = server.run(["capture-pane", "-p", "-J", "-t", pane_id, ";", *probe], **budget.options)
        screen, ending = text_wait_frame(result, marker, pane_id)
        last_text = screen if screen
        matched = last_text.include?(needle)
        remaining = budget.options.fetch(:timeout)

        if matched
          return TextWait::Result.__send__(:new, text: last_text, matched_at_entry: first_read)
        end
        if ending
          raise PaneDied.__send__(:new, ending, last_text)
        end

        text_wait_pause([interval, remaining].min, cancel)
        first_read = false
      end
    rescue DeadlineExceeded, Cancelled => error
      error.__send__(:attach_wait_text, last_text)
      raise
    end

    private

    def text_wait_frame(result, marker, pane_id)
      stderr = result.stderr
      # A capture hook can emit its own diagnostic before the state probe runs.
      state = /^unknown command: #{Regexp.escape(marker)}(%\d+)?,([01])?\n/n.match(stderr)
      if state
        # The parse error in stderr carries state independently of screen bytes.
        unless result.stdout.end_with?("\n") && (state[1] != pane_id || state[2])
          raise ProtocolError.new("tmux did not return a complete pane capture", phase: :read, delivery: :observed)
        end

        ending = if state[1] != pane_id
          :pane_gone
        elsif state[2] == "1"
          :pane_exited
        end
        return [result.text.freeze, ending]
      end

      # A failed capture can print hook output without reading the screen.
      if Internal::TmuxVersion.daemon_loss_delivery(result)
        return [nil, :server_gone]
      end
      if stderr.start_with?("no current target\n") ||
          stderr.match?(/\Acan't find (?:pane|window|session): #{Regexp.escape(pane_id)}\n/n)
        return [nil, :pane_gone]
      end

      raise CommandError.new("tmux could not read the pane screen", result: result, phase: :read)
    end

    def text_wait_pause(duration, cancel)
      if cancel
        cancel.reader.wait_readable(duration)
      else
        sleep(duration)
      end
    rescue IOError
      raise unless cancel&.cancelled?
    end
  end
end
