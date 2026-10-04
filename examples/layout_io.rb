# frozen_string_literal: true

# docs:begin main
require "libtmux"

LibTmux::Server.start do |server|
  receipt =
    server.new_session(
      name: "layout",
      command: ["/bin/sh"],
      receipt: true,
      environment: {
        "ENV" => "/dev/null"
      }
    )
  pane = receipt.pane
  side = pane.split(direction: :horizontal, size: "40%", command: ["/bin/cat"])
  receipt.window.select_layout("tiled")
  ids = receipt.window.list_panes.map(&:id)
  unless ids.sort == [pane.id, side.id].sort
    raise "Expected both panes after applying the layout"
  end

  expected = "pane prête"
  send_command =
    lambda do
      pane.send_text("printf '\\n%s %s\\n' 'pane' 'prête'")
      pane.send_keys("Enter")
    end
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
  if server.supports_control?
    server.open_control(session: receipt.entity.ref) do |control|
      control.exchange("display-message -p ready")
      output =
        control.subscribe(pane_id: pane.id, max_bytes: 8192, max_events: 32)
      send_command.call
      received = +"".b
      until received.include?(expected.b)
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        raise "No pane reply within five seconds" unless remaining.positive?
        event = output.next(timeout: remaining)
        received << event.data if event.data
      end
    end
  else
    send_command.call
  end

  loop do
    lines = pane.capture.text.lines(chomp: true)
    break if lines.include?(expected)

    if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      raise "No captured reply within five seconds"
    end
    sleep 0.02
  end
  puts "captured: #{expected}"

  bytes = "NUL\0\xff\n".b
  server.write_buffer(name: "demo", data: bytes)
  saved = server.read_buffer("demo").stdout
  raise "Expected the same buffer bytes" unless saved == bytes
  puts "buffer bytes: #{saved.bytesize}"
end
# docs:end main
