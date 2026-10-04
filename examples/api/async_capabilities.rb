# frozen_string_literal: true

begin
  # docs:begin main
  require "libtmux"
  require "libtmux/async"

  LibTmux::Server.start do |server|
    Async do |parent|
      LibTmux::Async.open(parent: parent, server: server) do |scope|
        report = scope.server.capabilities
        control = report.feature("control-mode")
        puts "Control mode requires tmux #{control.since}"
      end
    end.wait
  end
  # docs:end main
rescue StandardError => error
  warn "#{error.class}: #{error.message}"
  exit 1
end
