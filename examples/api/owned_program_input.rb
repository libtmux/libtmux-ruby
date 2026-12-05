# frozen_string_literal: true

begin
  # docs:begin main
  require "libtmux"
  require "rbconfig"

  command = [RbConfig.ruby, "-e", 'puts "Received: " + STDIN.readline.chomp']
  LibTmux::Server.start do |server|
    server.start_program(command) do |program|
      program.send_text("café")
      program.send_keys("Enter")
      result = program.wait
      reply = result.screen.lines(chomp: true).find { |line| line == "Received: café" }
      raise "Missing confirmation from the program" unless reply && result.exit_status == 0
      puts reply
    end
  end
  # docs:end main
rescue LibTmux::UnsupportedFeatureError => error
  warn "#{error.class}: #{error.message}"
  exit 1
end
