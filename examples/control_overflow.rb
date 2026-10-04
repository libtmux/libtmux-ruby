# frozen_string_literal: true

# docs:begin main
require "libtmux"

LibTmux::Server.start do |server|
  session = server.new_session(name: "control", command: ["/bin/cat"])
  window = session.list_windows.fetch(0)
  unless server.supports_control?
    begin
      server.open_control(session: session.ref)
      raise "Expected tmux to refuse control mode"
    rescue LibTmux::UnsupportedFeatureError => error
      raise unless error.delivery == :not_sent
    end
    next
  end

  server.open_control(session: session.ref) do |control|
    control.exchange("display-message -p ready", timeout: 5)
    reliable = control.subscribe(max_events: 1, max_bytes: 1024)
    tail = control.subscribe(mode: :tail, max_events: 1, max_bytes: 1024)
    3.times { |index| window.rename("event#{index}") }

    reply = control.exchange("display-message -p alive", timeout: 5)
    raise "Expected the reply alive" unless reply.blocks.last.body == "alive\n"
    unless reply.attribution == :boundary_window
      raise "Reply names the wrong source"
    end

    reliable.next(timeout: 5)
    begin
      reliable.next(timeout: 5)
      raise "Expected the reliable subscriber to report overflow"
    rescue LibTmux::SubscriptionOverflow
    end
    gap = tail.next(timeout: 5)
    unless gap.kind == :gap && gap.dropped_bytes.positive?
      raise "Expected an output gap with dropped bytes"
    end
  end
end
# docs:end main

puts "PASS control_overflow"
