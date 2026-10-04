# frozen_string_literal: true

begin
  # docs:begin main
  require "libtmux"

  LibTmux::Server.start do |server|
    created =
      server.new_session(
        name: "work",
        window_name: "main",
        command: ["/bin/cat"],
        receipt: true
      )
    ref = created.entity.ref
    puts "session: #{ref.id}"
    puts "name: #{server.session(ref).snapshot.name}"
    puts "window: #{created.window.id}"
    puts "pane: #{created.pane.id}"
  end
  # docs:end main
rescue StandardError => error
  warn "#{error.class}: #{error.message}"
  exit 1
end
