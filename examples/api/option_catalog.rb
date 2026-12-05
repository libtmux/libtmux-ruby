# frozen_string_literal: true

# docs:begin main
require "libtmux"

catalog = LibTmux::OptionCatalog
history = catalog.options.fetch("history-limit")
position = catalog.options.fetch("status-position")
created = catalog.hooks.fetch("pane-created")

puts "tmux source: #{catalog.tmux_version}"
puts "history-limit: #{history.type}, #{history.scopes.join(", ")}, " \
       "#{history.range}"
puts "status-position: #{position.choices.join(", ")}"
puts "pane-created: #{created.scopes.join(", ")}"
# docs:end main
