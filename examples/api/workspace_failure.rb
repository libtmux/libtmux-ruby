# frozen_string_literal: true

begin
  # docs:begin main
  require "json"
  require "libtmux"
  require "libtmux/workspace"

  LibTmux::Server.start do |server|
    server.new_session(name: "borrowed", command: ["/bin/cat"])
    document = {
      session_name: "crowded",
      windows: [{ window_name: "small", panes: Array.new(40) { {} } }]
    }
    crowded =
      LibTmux::Workspace.parse(
        JSON.generate(document),
        format: :json,
        base_directory: __dir__
      )
    begin
      crowded.plan.apply(server: server, compensate: true)
    rescue LibTmux::Workspace::ApplyError => error
      puts "failed action: #{error.result.failed_action}"
      puts "created a session: #{error.result.created_refs.key?("session")}"
      puts "compensation: #{error.result.compensation}"
    end
    sessions = server.list_sessions.map { |session| session.snapshot.name }
    puts "sessions: #{sessions.join(", ")}"
  end
  # docs:end main
rescue StandardError => error
  warn "#{error.class}: #{error.message}"
  exit 1
end
