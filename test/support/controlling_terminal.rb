# frozen_string_literal: true

require "io/console"
require "pty"
require "timeout"
require_relative "sandbox"

module LibTmuxTest
  module ControllingTerminal
    private

    def with_controlling_terminal(command, environment: {}, **options)
      environment = Sandbox.scrub.merge("TERM" => "xterm").merge(environment)
      PTY.spawn(environment, *command, **options) do |output, input, pid|
        input.winsize = [24, 80]
        return yield output, input, pid
      ensure
        begin
          unless Process.waitpid(pid, Process::WNOHANG)
            Process.kill("KILL", -pid)
            Process.waitpid(pid)
          end
        rescue Errno::ECHILD, Errno::ESRCH
        end
      end
    end

    def wait_for_terminal_draw(output, marker)
      display = +"".b
      Timeout.timeout(HANG_GUARD_SECONDS) do
        display << output.readpartial(4096) until display.include?(marker)
      end
    rescue EOFError, Errno::EIO
      flunk "Terminal closed before drawing #{marker.inspect}: #{display.inspect}"
    rescue Timeout::Error
      flunk "Terminal did not draw #{marker.inspect} within #{HANG_GUARD_SECONDS} seconds: #{display.inspect}"
    end

    def read_terminal_exit(output, pid)
      display = +"".b
      Timeout.timeout(HANG_GUARD_SECONDS) do
        begin
          loop { display << output.readpartial(4096) }
        rescue EOFError, Errno::EIO
        end
        [display, Process.waitpid2(pid).last.exitstatus]
      end
    rescue Timeout::Error
      flunk "Terminal did not close within #{HANG_GUARD_SECONDS} seconds: #{display.inspect}"
    end
  end
end
