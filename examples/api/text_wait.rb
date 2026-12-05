# frozen_string_literal: true

# docs:begin main
require "libtmux"

program = <<~'RUBY'
  STDOUT.sync = true
  puts "Reply from the fixture" if gets&.chomp == "green"
  STDIN.read
RUBY

LibTmux::Server.start do |server|
  pane =
    server.new_session(
      name: "reply",
      command: [Gem.ruby, "-e", program],
      receipt: true
    ).pane
  pane.send_text("green")
  pane.send_keys("Enter")

  reply = "Reply from the fixture"
  result = pane.wait_for_text(reply)
  puts result
         .text
         .lines(chomp: true)
         .map(&:rstrip)
         .find { |line| line == reply }
end
# docs:end main
