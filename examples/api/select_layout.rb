# frozen_string_literal: true

require "libtmux"

LibTmux::Server.start do |server|
  created =
    server.new_session(
      name: "work",
      command: ["/bin/cat"],
      width: 81,
      height: 24,
      receipt: true
    )
  window = created.window
  window.split(direction: :vertical, command: ["/bin/cat"])
  window.select_layout(:even_horizontal)

  layout = window.snapshot
  widths = layout.panes.map(&:width)
  full_height = layout.panes.all? { |pane| pane.height == layout.height }
  raise "Expected two equal columns" unless widths == [40, 40] && full_height
  puts "Pane widths: #{widths.join(", ")}"
end
