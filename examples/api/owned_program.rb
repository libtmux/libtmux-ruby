# frozen_string_literal: true

begin
  # docs:begin main
  require "libtmux"
  require "rbconfig"

  command = [
    RbConfig.ruby,
    "-e",
    "warn ARGV.fetch(0); exit 7",
    "Migration stopped: café table missing"
  ]

  result = LibTmux.run_program(command)
  diagnostic =
    result
      .screen
      .lines(chomp: true)
      .find { |line| line.start_with?("Migration stopped:") }
  unless result.exit_status == 7 && diagnostic
    raise "Expected a migration failure with a diagnostic"
  end

  puts "Exit #{result.exit_status}. #{diagnostic}"
  # docs:end main
rescue StandardError => error
  warn "#{error.class}: #{error.message}"
  exit 1
end
