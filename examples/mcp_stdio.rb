# frozen_string_literal: true

# docs:begin main
require "libtmux"
require "json"
require "open3"
require "timeout"

LibTmux::Server.start do |server|
  server.new_session(name: "protocol", command: ["/bin/cat"])
  executable = Gem.bin_path("libtmux-mcp", "libtmux-mcp")
  command = [
    Gem.ruby,
    "-W:no-experimental",
    executable,
    "--socket",
    server.endpoint.socket_path
  ]
  Open3.popen3(*command, pgroup: true) do |input, output, errors, child|
    request =
      lambda do |id, method, params = {}, timeout:|
        frame = { jsonrpc: "2.0", id: id, method: method, params: params }
        input.puts(JSON.generate(frame))
        reply = JSON.parse(Timeout.timeout(timeout) { output.readline })
        unless reply.fetch("id") == id
          raise "Expected reply #{id} for #{method}"
        end

        reply.fetch("result")
      rescue Timeout::Error
        raise "Timed out waiting for #{method} after #{timeout} seconds"
      rescue EOFError
        raise "MCP closed before replying to #{method}"
      end

    initialization =
      request.call(
        1,
        "initialize",
        {
          protocolVersion: "2025-11-25",
          capabilities: {
          },
          clientInfo: {
            name: "recipe",
            version: "1"
          }
        },
        timeout: 10
      )
    puts "initialized: #{initialization.fetch("protocolVersion")}"
    input.puts(
      JSON.generate({ jsonrpc: "2.0", method: "notifications/initialized" })
    )
    tools = request.call(2, "tools/list", timeout: 5).fetch("tools")
    puts "tools: #{tools.map { |tool| tool.fetch("name") }.sort.join(", ")}"
    input.close
    raise "MCP did not exit after EOF" unless child.join(2)
    raise "MCP exited #{child.value.exitstatus}" unless child.value.success?
    unless errors.read_nonblock(1, exception: false).nil?
      raise "MCP wrote to stderr"
    end

    puts "MCP exit: #{child.value.exitstatus}"
  ensure
    input.close unless input.closed?
    unless child.join(2)
      begin
        Process.kill("KILL", -child.pid)
      rescue Errno::ESRCH
      end
    end
  end
end
# docs:end main
