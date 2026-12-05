# frozen_string_literal: true

require "libtmux"
require "io/wait"

module Example
  MCP_STARTUP_TIMEOUT = 10
  MCP_RESPONSE_TIMEOUT = 5
  MCP_SHUTDOWN_TIMEOUT = 2

  class FrameReader
    MAX_BYTES = 1 << 20

    def initialize(io, child: nil)
      @io, @child = io, child
      @buffer = +"".b
    end

    def read(stage, timeout:)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      loop do
        ending = @buffer.index("\n")
        return @buffer.slice!(0, ending + 1).chomp if ending

        raise "#{stage} exceeded the frame byte limit" if @buffer.bytesize >= MAX_BYTES

        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        remaining = timeout - elapsed
        unless remaining.positive?
          raise "#{stage} did not return a complete frame after #{format("%.2f", elapsed)}s#{child_state}"
        end

        case (chunk = @io.read_nonblock([16_384, MAX_BYTES - @buffer.bytesize].min, exception: false))
        when :wait_readable then @io.wait_readable(remaining)
        when nil then raise "#{stage} closed before returning a complete frame#{child_state}"
        else @buffer << chunk
        end
      end
    end

    private

    def child_state
      return "" unless @child
      return " (child still running)" unless @child.join(0)

      " (child #{@child.value})"
    end
  end

  def self.reap_protocol_child(input, process)
    input.close unless input.closed?
    return if process.join(MCP_SHUTDOWN_TIMEOUT)

    begin
      Process.kill("KILL", process.pid)
    rescue Errno::ESRCH
      # The process can exit between the wait and the signal.
    end
    process.join
  end

  def self.executable
    ENV.fetch("LIBTMUX_TEST_TMUX", "tmux")
  end

  def self.check(value, message)
    raise message unless value
  end

  def self.raises(type)
    begin
      yield
    rescue type => error
      return error
    end
    raise "expected #{type}"
  end

  # Control clients attach only to tmux 3.7 and newer.
  def self.control?(server)
    server.supports_control?
  end

  def self.refuses_control(server, session)
    error = raises(LibTmux::UnsupportedFeatureError) { server.open_control(session: session.ref) }
    check(error.delivery == :not_sent, "control refusal reported a dispatch")
    check(server.list_clients.empty?, "a control client attached")
  end

  def self.run(name)
    path = pid = nil
    LibTmux::Server.start(executable: executable) do |server|
      path = server.endpoint.socket_path
      pid = Integer(server.run(["display-message", "-p", '#{pid}']).text, 10)
      yield server
    end
    check(!File.exist?(File.dirname(path)), "owned directory survived close")
    raises(Errno::ECHILD) { Process.waitpid(pid, Process::WNOHANG) }
    if ENV["LIBTMUX_EXAMPLE_INSTALLED"]
      own = $LOADED_FEATURES.select { |feature| feature.include?("/libtmux/") || feature.end_with?("/libtmux.rb") }
      installed_home = File.realpath(ENV.fetch("GEM_HOME")) + File::SEPARATOR
      check(own.all? { |feature| File.realpath(feature).start_with?(installed_home) }, "example loaded repository source")
    end
    puts "PASS #{name}"
  end
end
