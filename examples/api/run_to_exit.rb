# frozen_string_literal: true

require "libtmux"
require "rbconfig"

LibTmux::Server.start do |server|
  server.options(scope: :window).set("remain-on-exit", true)
  hooks = server.hooks(scope: :session)
  hooks.set("pane-died", command: "wait-for -S build-finished")
  worker = [RbConfig.ruby, "-e", "warn ARGV.fetch(0); exit 7", "Missing résumé"]
  pane = server.new_session(name: "build", command: worker, receipt: true).pane

  server.wait_for("build-finished", timeout: 5)
  state = pane.snapshot
  unless state.dead? && state.dead_status
    raise "Build pane did not report an exit status"
  end

  lines = pane.capture(start: "-").text.lines(chomp: true)
  diagnostic = lines.find { |line| line == "Missing résumé" }
  unless state.dead_status == 7 && diagnostic
    raise "Expected the failed build and its diagnostic"
  end

  puts "Exit #{state.dead_status}: #{diagnostic}"
end
