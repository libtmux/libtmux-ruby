# Executable recipes

Install the core gem for the query, layout, window, cancellation and control
recipes. Save any Ruby block as `recipe.rb`. Each block starts its own tmux
server and closes it when the program ends.

```console
$ gem install libtmux
```

```console
$ ruby recipe.rb
```

## Captured queries

The selection still has two panes after a third window is created. Filter
the captured records after closing the server.

<!-- example: list_filter/main -->
```ruby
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
```
<!-- /example -->

## Layout and bytes

Split and tile a window, send a shell command and capture its UTF-8 reply.
On tmux 3.7 and newer, the example waits for a control output event. On older
releases it checks the pane capture for the reply. Buffer data round-trips as
bytes.

<!-- example: layout_io/main -->
```ruby
require "libtmux"

LibTmux::Server.start do |server|
  receipt =
    server.new_session(
      name: "layout",
      command: ["/bin/sh"],
      receipt: true,
      environment: {
        "ENV" => "/dev/null"
      }
    )
  pane = receipt.pane
  side = pane.split(direction: :horizontal, size: "40%", command: ["/bin/cat"])
  receipt.window.select_layout("tiled")
  ids = receipt.window.list_panes.map(&:id)
  unless ids.sort == [pane.id, side.id].sort
    raise "Expected both panes after applying the layout"
  end

  expected = "pane prête"
  send_command =
    lambda do
      pane.send_text("printf '\\n%s %s\\n' 'pane' 'prête'")
      pane.send_keys("Enter")
    end
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
  if server.supports_control?
    server.open_control(session: receipt.entity.ref) do |control|
      control.exchange("display-message -p ready")
      output =
        control.subscribe(pane_id: pane.id, max_bytes: 8192, max_events: 32)
      send_command.call
      received = +"".b
      until received.include?(expected.b)
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        raise "No pane reply within five seconds" unless remaining.positive?
        event = output.next(timeout: remaining)
        received << event.data if event.data
      end
    end
  else
    send_command.call
  end

  loop do
    lines = pane.capture.text.lines(chomp: true)
    break if lines.include?(expected)

    if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      raise "No captured reply within five seconds"
    end
    sleep 0.02
  end
  puts "captured: #{expected}"

  bytes = "NUL\0\xff\n".b
  server.write_buffer(name: "demo", data: bytes)
  saved = server.read_buffer("demo").stdout
  raise "Expected the same buffer bytes" unless saved == bytes
  puts "buffer bytes: #{saved.bytesize}"
end
```
<!-- /example -->

## One window at three indexes

Link a window at two additional indexes. All three links refer to the same
window.

<!-- example: api_link_window/main -->
```ruby
require "libtmux"

LibTmux::Server.start do |server|
  session = server.new_session(name: "links", command: ["/bin/cat"])
  window = session.list_windows.fetch(0)
  session.link_window(window.ref, index: 4)
  session.link_window(window.ref, index: 9)
  links = session.list_window_links
  puts "indexes: #{links.map(&:index).join(", ")}"
  puts "windows: #{links.map { |link| link.window.id }.uniq.join(", ")}"
end
```
<!-- /example -->

## Blocking request cancellation

Wait for a tmux signal confirming dispatch, then cancel the blocked request
from the calling thread. The cancellation reports `possibly_sent`.

<!-- example: api_cancellation/main -->
```ruby
require "libtmux"

LibTmux::Server.start do |server|
  server.new_session(name: "work", command: ["/bin/cat"])
  cancellation = LibTmux::Cancellation.new
  waiting =
    Thread.new do
      server.run(
        %w[wait-for -S ready ; wait-for held],
        timeout: 5,
        cancel: cancellation
      )
    rescue LibTmux::Cancelled => error
      error
    end
  server.wait_for("ready", timeout: 5)
  cancellation.cancel
  failure = waiting.value
  puts "request: #{failure.class}"
  puts "delivery: #{failure.delivery}"
ensure
  begin
    cancellation&.cancel
    waiting&.join
  ensure
    cancellation&.close
  end
end
```
<!-- /example -->

## Async capture and cancellation

Install the Async companion gem.

```console
$ gem install libtmux-async
```

One task waits while a second captures the pane. Cancel the waiting task and
check that its tmux client was reaped.

<!-- example: async_cancel/main -->
```ruby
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
```
<!-- /example -->

## Control overflow

On tmux 3.7 and newer, a full reliable subscription raises
`SubscriptionOverflow`. A tail subscription reports a gap. Command replies
still arrive. On older releases the example checks the control-mode refusal.

<!-- example: control_overflow/main -->
```ruby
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
```
<!-- /example -->

## Failure inside a group

The first mutation takes effect before the second command fails. The group
reports the aggregate status and records each step's outcome as unknown.

<!-- example: api_run_group/main -->
```ruby
require "libtmux"

LibTmux::Server.start do |server|
  server.new_session(name: "work", command: ["/bin/cat"])
  group =
    server.run_group(
      [
        %w[set-option -g @before kept],
        %w[select-pane -t %4294967294],
        ["set-option", "-g", "@after", "never run"]
      ]
    )
  puts "success: #{group.success?}"
  puts "steps: #{group.steps.map { |step| step.fetch(:outcome) }.join(", ")}"
  before = server.options(scope: :session).get("@before").as(:string)
  puts "@before: #{before}"
end
```
<!-- /example -->

## Resume a failed terminal job

Copy the [inventory job program](../examples/job_resume.rb) to
`job_resume.rb` and run it with the installed core gem and tmux 3.6 or newer.
The first worker normalizes names and counts. The second adds counts for each
name.

```console
$ printf 'Apple\t2\napple\t1\nPear\t4\n' > inventory.tsv
```

Use a fresh state directory to see the injected failure. The command exits
with status 23 and prints the failed stage and its retained terminal output,
including `injected failure in summarize (résumé)`.

```console
$ ruby job_resume.rb inventory.tsv inventory-state --fail-summarize
```

Retry with the same input and state. The first stage is cached and the second
finishes with totals of 3 apples and 4 pears.

```console
$ ruby job_resume.rb inventory.tsv inventory-state
```

Each checkpoint records digests for the input, the stage's source and its
artifact. A changed input or an edited artifact invalidates its checkpoint.
A cached run needs no tmux daemon.

The job enables `remain-on-exit` and registers a `pane-died` hook on its
private daemon. After [`Server#wait_for`](reference/api.md#libtmuxserver)
receives the hook's signal, the job uses the
[creation receipt](reference/behavior.md#creation) to find the pane and
read `dead_status` from its [snapshot](reference/api.md#libtmuxpanesnapshot).

The job reads recent history from the retained pane if a worker fails.
After a recorded zero exit status, it installs the artifact and writes its
checkpoint. It closes the owned server before returning from a failed or
successful run.

## MCP protocol

Install the MCP companion gem.

```console
$ gem install libtmux-mcp
```

Send requests through an in-process stdio transport. Read the negotiated
protocol version and count the panes in a snapshot.

<!-- example: mcp_in_process/main -->
```ruby
require "libtmux"
require "libtmux/mcp"
require "json"

LibTmux::Server.start do |server|
  server.new_session(name: "protocol", command: ["/bin/cat"])
  Async do |parent|
    LibTmux::Async.open(parent: parent, server: server) do |scope|
      IO.pipe do |requests, send_request|
        IO.pipe do |receive_reply, replies|
          app =
            LibTmux::MCP::Application.new(
              server: scope.server,
              endpoint_name: "example"
            )
          begin
            transport =
              LibTmux::MCP::StdioTransport.new(
                server: app.sdk_server,
                parent: parent,
                input: requests,
                output: replies
              )
            runner = parent.async { transport.run }
            request =
              lambda do |id, method, params, timeout:|
                frame = {
                  jsonrpc: "2.0",
                  id: id,
                  method: method,
                  params: params
                }
                send_request.puts(JSON.generate(frame))
                line = parent.with_timeout(timeout) { receive_reply.readline }
                reply = JSON.parse(line)
                raise "Expected reply #{id}" unless reply.fetch("id") == id

                reply.fetch("result")
              end
            initialized =
              request.call(
                1,
                "initialize",
                {
                  protocolVersion: "2025-11-25",
                  capabilities: {
                  },
                  clientInfo: {
                    name: "recipe",
                    version: "1"
                  }
                },
                timeout: 10
              )
            puts "protocol version: #{initialized.fetch("protocolVersion")}"
            send_request.puts(
              JSON.generate(
                { jsonrpc: "2.0", method: "notifications/initialized" }
              )
            )
            snapshot =
              request.call(
                2,
                "tools/call",
                { name: "tmux_snapshot", arguments: { entity: "pane" } },
                timeout: 5
              )
            data = snapshot.fetch("structuredContent").fetch("data")
            panes = data.fetch("items")
            puts "panes: #{panes.length}"
            send_request.close
            runner.wait(timeout: 5)
          ensure
            begin
              transport&.close
            ensure
              app.close
            end
          end
        end
      end
    end
  end.wait
end
```
<!-- /example -->

The installed executable accepts newline-delimited JSON-RPC on stdin. This
program initializes the connection, lists the default tools and observes a
successful exit after EOF. Initialization and later replies use separate
deadlines.

<!-- example: mcp_stdio/main -->
```ruby
require "libtmux"
require "json"
require "open3"
require "timeout"

LibTmux::Server.start do |server|
  server.new_session(name: "protocol", command: ["/bin/cat"])
  executable = Gem.bin_path("libtmux-mcp", "libtmux-mcp")
  command = [
    Gem.ruby,
    "-W:no-experimental",
    executable,
    "--socket",
    server.endpoint.socket_path
  ]
  Open3.popen3(*command, pgroup: true) do |input, output, errors, child|
    request =
      lambda do |id, method, params = {}, timeout:|
        frame = { jsonrpc: "2.0", id: id, method: method, params: params }
        input.puts(JSON.generate(frame))
        reply = JSON.parse(Timeout.timeout(timeout) { output.readline })
        unless reply.fetch("id") == id
          raise "Expected reply #{id} for #{method}"
        end

        reply.fetch("result")
      rescue Timeout::Error
        raise "Timed out waiting for #{method} after #{timeout} seconds"
      rescue EOFError
        raise "MCP closed before replying to #{method}"
      end

    initialization =
      request.call(
        1,
        "initialize",
        {
          protocolVersion: "2025-11-25",
          capabilities: {
          },
          clientInfo: {
            name: "recipe",
            version: "1"
          }
        },
        timeout: 10
      )
    puts "initialized: #{initialization.fetch("protocolVersion")}"
    input.puts(
      JSON.generate({ jsonrpc: "2.0", method: "notifications/initialized" })
    )
    tools = request.call(2, "tools/list", timeout: 5).fetch("tools")
    puts "tools: #{tools.map { |tool| tool.fetch("name") }.sort.join(", ")}"
    input.close
    raise "MCP did not exit after EOF" unless child.join(2)
    raise "MCP exited #{child.value.exitstatus}" unless child.value.success?
    unless errors.read_nonblock(1, exception: false).nil?
      raise "MCP wrote to stderr"
    end

    puts "MCP exit: #{child.value.exitstatus}"
  ensure
    input.close unless input.closed?
    unless child.join(2)
      begin
        Process.kill("KILL", -child.pid)
      rescue Errno::ESRCH
      end
    end
  end
end
```
<!-- /example -->

See the [full protocol example](../examples/mcp_protocol.rb) for cancellation
and authored execution in an enrolled zsh pane. It reports the request stage and
child state when a protocol deadline expires.

## Workspace plan, load and failure

Install the workspace companion gem.

```console
$ gem install libtmux-workspace
```

Write a configuration to a temporary file, inspect the plan, then apply it.
The example prints the number of steps and the created session name.

<!-- example: api_workspace_apply/main -->
```ruby
require "libtmux"
require "libtmux/workspace"
require "tmpdir"

document = <<~'YAML'
  session_name: work
  environment:
    PROJECT_MODE: development
  windows:
    - window_name: editor
      window_index: 1
      layout: tiled
      panes:
        - shell_command: printf 'editor ready\n'
        - {}
YAML

Dir.mktmpdir("workspace-") do |directory|
  path = File.join(directory, "workspace.yaml")
  File.write(path, document)
  LibTmux::Server.start do |server|
    workspace = LibTmux::Workspace.load(path)
    plan = workspace.plan(snapshot: server.snapshot)
    puts "planned steps: #{plan.steps.length}"
    result = plan.apply(server: server)
    puts "applied: #{result.success?}"
    sessions = server.list_sessions.map { |session| session.snapshot.name }
    puts "sessions: #{sessions.join(", ")}"
  end
end
```
<!-- /example -->

To inspect a partial apply, plan more splits than the window can fit.
Compensation removes the incomplete session and preserves the borrowed one.

<!-- example: api_workspace_failure/main -->
```ruby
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
```
<!-- /example -->

See the [full workspace example](../examples/workspace_apply.rb) for the
installed executable's validation, planning, loading and client switching.
