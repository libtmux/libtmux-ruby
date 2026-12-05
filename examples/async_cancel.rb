# frozen_string_literal: true

# docs:begin main
require "libtmux"
require "libtmux/async"

LibTmux::Server.start do |server|
  server.new_session(name: "async", command: ["/bin/cat"])
  Async do |parent|
    LibTmux::Async.open(parent: parent, server: server) do |scope|
      waiting =
        parent.async do
          scope.server.run(%w[wait-for -S ready ; wait-for held], timeout: 5)
        rescue LibTmux::Cancelled => error
          error
        end
      scope.server.wait_for("ready", timeout: 5)
      panes = scope.server.list_panes.map(&:ref)
      captures =
        scope.map(panes, concurrency: 2) do |ref|
          scope.server.pane(ref).capture
        end
      raise "A pane capture failed" unless captures.all?(&:success?)
      puts "captures: #{captures.length}"

      waiting.cancel
      failure = waiting.wait
      unless failure.is_a?(LibTmux::Cancelled)
        raise "Expected a cancelled request"
      end
      unless failure.delivery == :possibly_sent
        raise "Expected a dispatched request"
      end
      begin
        Process.waitpid(failure.pid, Process::WNOHANG)
        raise "Expected the tmux client to be reaped"
      rescue Errno::ECHILD
      end
      puts "cancelled delivery: #{failure.delivery}"
    end
  end.wait
end
# docs:end main
