# frozen_string_literal: true

# docs:begin main
require "libtmux"
require "libtmux/mcp"
require "json"

LibTmux::Server.start do |server|
  server.new_session(name: "protocol", command: ["/bin/cat"])
  Async do |parent|
    LibTmux::Async.open(parent: parent, server: server) do |scope|
      IO.pipe do |requests, send_request|
        IO.pipe do |receive_reply, replies|
          app =
            LibTmux::MCP::Application.new(
              server: scope.server,
              endpoint_name: "example"
            )
          begin
            transport =
              LibTmux::MCP::StdioTransport.new(
                server: app.sdk_server,
                parent: parent,
                input: requests,
                output: replies
              )
            runner = parent.async { transport.run }
            request =
              lambda do |id, method, params, timeout:|
                frame = {
                  jsonrpc: "2.0",
                  id: id,
                  method: method,
                  params: params
                }
                send_request.puts(JSON.generate(frame))
                line = parent.with_timeout(timeout) { receive_reply.readline }
                reply = JSON.parse(line)
                raise "Expected reply #{id}" unless reply.fetch("id") == id

                reply.fetch("result")
              end
            initialized =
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
            puts "protocol version: #{initialized.fetch("protocolVersion")}"
            send_request.puts(
              JSON.generate(
                { jsonrpc: "2.0", method: "notifications/initialized" }
              )
            )
            snapshot =
              request.call(
                2,
                "tools/call",
                { name: "tmux_snapshot", arguments: { entity: "pane" } },
                timeout: 5
              )
            data = snapshot.fetch("structuredContent").fetch("data")
            panes = data.fetch("items")
            puts "panes: #{panes.length}"
            send_request.close
            runner.wait(timeout: 5)
          ensure
            begin
              transport&.close
            ensure
              app.close
            end
          end
        end
      end
    end
  end.wait
end
# docs:end main
