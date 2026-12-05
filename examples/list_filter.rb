# frozen_string_literal: true

# docs:begin main
require "libtmux"

panes =
  LibTmux::Server.start do |server|
    session = server.new_session(name: "capture", command: ["/bin/cat"])
    session.new_window(name: "second", command: ["/bin/cat"])
    captured = server.snapshot.panes
    session.new_window(name: "later", command: ["/bin/cat"])
    captured
  end

first = panes.one(id: panes.first.id)
puts "captured panes: #{panes.size}"
puts "first pane: #{first.id}"
puts "missing pane: #{panes.one_or_nil(id: "%4294967294").inspect}"
begin
  panes.one
rescue LibTmux::MultipleMatchesError
  puts "one: multiple matches"
end
# docs:end main
