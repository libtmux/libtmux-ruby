# frozen_string_literal: true

# docs:begin main
require "libtmux"
require "rbconfig"

def wait_until(message)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
  loop do
    remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
    raise message unless remaining.positive?
    result = yield remaining
    return result if result

    sleep [0.02, remaining].min
  end
end

greeting_command = [RbConfig.ruby, "-e", <<~'RUBY']
  $stdout.sync = true
  puts "What is your name?"
  name = STDIN.gets or exit 1
  puts "Hello, #{name.chomp}!"
RUBY

LibTmux::Server.start do |server|
  server.options(scope: :window).set("remain-on-exit", true)
  pane =
    server.new_session(
      name: "greeting",
      command: greeting_command,
      receipt: true
    ).pane

  wait_until("CLI did not prompt for a name") do |remaining|
    lines = pane.capture(timeout: remaining).text.lines(chomp: true)
    lines.include?("What is your name?")
  end
  pane.send_text("Ada")
  pane.send_keys("Enter")

  status =
    wait_until("CLI did not report an exit status") do |remaining|
      state = pane.snapshot(timeout: remaining)
      state.dead_status if state.dead?
    end
  raise "CLI exited with status #{status}" unless status == 0

  greeting =
    pane
      .capture(start: "-")
      .text
      .lines(chomp: true)
      .find { |line| line == "Hello, Ada!" }
  raise "CLI did not greet Ada" unless greeting
  puts greeting
end
# docs:end main
