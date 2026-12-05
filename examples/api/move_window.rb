# frozen_string_literal: true

require "libtmux"

LibTmux::Server.start do |server|
  session = server.new_session(name: "work", command: ["/bin/cat"])
  link = session.list_window_links.fetch(0)
  id = link.window.id
  link.move(session: session.ref, index: 7)

  moved = session.list_window_links.find { |current| current.window.id == id }
  raise "Expected the window at index 7" unless moved&.index == 7
  puts "Window #{moved.window.id} is at index #{moved.index}"
end
