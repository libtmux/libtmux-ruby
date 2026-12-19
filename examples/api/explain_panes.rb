# frozen_string_literal: true

begin
  # docs:begin main
  require "libtmux"

  LibTmux::Server.start do |server|
    server.new_session(name: "work", window_name: "work", command: ["/bin/cat"])
    criteria = {active: true, window: {is: {name: "work"}}}
    plan = server.explain_panes(where: criteria)
    puts "tmux reads: #{plan.fetch(:capture)}"
    pushed = plan.fetch(:pushed)
    puts "tmux filters: #{pushed ? pushed.fetch('format') : 'nothing'}"
    puts "Ruby filters: #{plan.fetch(:residual).fetch('where').keys.join(', ')}"
    puts "matching panes: #{server.search_panes(where: criteria).length}"
  end
  # docs:end main
rescue StandardError => error
  warn "#{error.class}: #{error.message}"
  exit 1
end
