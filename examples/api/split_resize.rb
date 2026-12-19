# frozen_string_literal: true

begin
  # docs:begin main
  require "libtmux"

  LibTmux::Server.start do |server|
    created = server.new_session(command: ["/bin/sh"], receipt: true)
    pane = created.pane
    side = pane.split(direction: :horizontal, size: "40%")

    pane.send_line("printf 'caf%s\\n' 'é'")
    screen = pane.wait_for_text("café", timeout: 5.0)
    line = screen.text.lines(chomp: true).find { |text| text == "café" }
    puts "captured: #{line}"

    created.window.resize(width: 100, height: 30)
    side.resize(width: 20)
    puts "side pane: #{side.snapshot.width} columns"
  end
  # docs:end main
rescue StandardError => error
  warn "#{error.class}: #{error.message}"
  exit 1
end
