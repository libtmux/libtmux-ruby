# Executable recipes

Each program starts its own tmux server, asserts its result and removes the
server. The excerpts below leave out the imports and the server setup: the
shared [support module](../examples/support.rb) supplies `Example.check` and
the `server`, and the complete program each section links starts with its
requires.

Run a program from the repository after installing its required local gems:

```console
$ ruby examples/window_links.rb
```

[The manifest](../examples/manifest.json) lists each program and the source
region shown below.

## Captured queries

[Complete list/filter/exact-one program](../examples/list_filter.rb). A fresh
window does not alter an existing capture; local filtering still works after
the binding closes.

<!-- example: list_filter/main -->
```ruby
session = server.new_session(name: "capture", command: ["/bin/cat"])
session.new_window(name: "second", command: ["/bin/cat"])
snapshot = server.snapshot
panes = snapshot.panes
first = panes.one(id: panes.first.id)
session.new_window(name: "later", command: ["/bin/cat"])
Example.check(panes.size == 2, "captured membership changed")
Example.check(panes.where(id: first.id).one.ref == first.ref, "wrong exact match")
Example.raises(LibTmux::MultipleMatchesError) { panes.one }
Example.check(panes.one_or_nil(id: "%4294967294").nil?, "missing pane was invented")
```
<!-- /example -->

## Layout and bytes

[Complete layout/capture/send program](../examples/layout_io.rb). On tmux 3.7
and newer, a control output event shows the input reached the pane before
capture; older daemons refuse the control client. Binary buffers round-trip
undecoded.

<!-- example: layout_io/main -->
```ruby
receipt = server.new_session(name: "layout", command: ["/bin/cat"], receipt: true)
pane = receipt.pane
second = pane.split(direction: :horizontal, size: "40%", command: ["/bin/cat"])
receipt.window.select_layout("tiled")
Example.check(receipt.window.list_panes.map(&:id).sort == [pane.id, second.id].sort, "assigned pane IDs differ")
if Example.control?(server)
  server.open_control(session: receipt.entity.ref) do |control|
    control.exchange("display-message -p ready", timeout: 0.5)
    output = control.subscribe(pane_id: pane.id, max_bytes: 8192, max_events: 32)
    literal = "literal; #{'#{pane_id}'} $HOME"
    pane.send_text(literal)
    bytes = "".b
    bytes << output.next(timeout: 0.5).data until bytes.include?(literal)
    Example.check(pane.capture.stdout.include?(literal), "capture lost literal input")
  end
else
  Example.refuses_control(server, receipt.entity)
end
payload = "NUL\0\xff\n".b
server.write_buffer(name: "bytes", data: payload)
Example.check(server.read_buffer("bytes").stdout == payload, "buffer bytes changed")
```
<!-- /example -->

## One window at three indexes

[Complete window-link program](../examples/window_links.rb). Window identity
and selection context remain distinct.

<!-- example: window_links/main -->
```ruby
session = server.new_session(name: "links", command: ["/bin/cat"])
window = session.list_windows.fetch(0)
session.link_window(window.ref, index: 4)
session.link_window(window.ref, index: 9)
links = session.list_window_links
Example.check(links.map(&:index) == [0, 4, 9], "link indexes differ")
Example.check(links.map { |link| link.window.ref }.uniq == [window.ref], "window identity split")
Example.check(links.map(&:ref).uniq.length == 3, "link contexts collapsed")
links.find { |link| link.index == 9 }.select
Example.check(session.display('#{window_index}').text == "9\n", "wrong current link")
```
<!-- /example -->

## Blocking request cancellation

[Complete plain-Ruby cancellation program](../examples/cancel.rb). A tmux event
shows dispatch before another thread cancels the blocked client. The program
joins the caller, checks that the client was reaped, and closes the token.

<!-- example: cancel/main -->
```ruby
cancellation = LibTmux::Cancellation.new
waiting = nil
begin
  waiting = Thread.new do
    server.run(["wait-for", "-S", "ready", ";", "wait-for", "held"],
      timeout: 0.5, cancel: cancellation)
  rescue LibTmux::Cancelled => error
    error
  end
  server.wait_for("ready", timeout: 0.5)
  cancellation.cancel
  failure = waiting.value
  Example.check(failure.is_a?(LibTmux::Cancelled), "cancellation lost")
  Example.check(failure.delivery == :possibly_sent, "dispatched wait claimed no effects")
  Example.raises(Errno::ECHILD) { Process.waitpid(failure.pid, Process::WNOHANG) }
  Example.check(server.diagnostics.fetch(:admitted_requests).zero?, "client remains admitted")
ensure
  begin
    cancellation.cancel
    waiting&.join
  ensure
    cancellation.close
  end
end
```
<!-- /example -->

## Async capture and cancellation

[Complete Async program](../examples/async_cancel.rb). A second task captures
while another tmux client waits; cancellation retires that client's process.

<!-- example: async_cancel/main -->
```ruby
Async do |parent|
  LibTmux::Async.open(parent: parent, server: server) do |scope|
    waiting = parent.async do
      scope.server.run(["wait-for", "-S", "ready", ";", "wait-for", "held"], timeout: 0.5)
    rescue LibTmux::Cancelled => error
      error
    end
    scope.server.wait_for("ready", timeout: 0.5)
    Example.check(scope.diagnostics.fetch(:active_process_slots) == 1, "waiting client lost its slot")
    captures = scope.map(scope.server.list_panes.map(&:ref), concurrency: 2) do |ref|
      scope.server.pane(ref).capture
    end
    Example.check(captures.all?(&:success?), "sibling captures stalled")
    waiting.cancel
    failure = waiting.wait
    Example.check(failure.is_a?(LibTmux::Cancelled), "cancellation lost")
    Example.check(failure.delivery == :possibly_sent, "cancelled dispatch claimed no effects")
    Example.raises(Errno::ECHILD) { Process.waitpid(failure.pid, Process::WNOHANG) }
    Example.check(scope.server.diagnostics.fetch(:admitted_requests).zero?, "cancelled client remains admitted")
  end
end.wait
```
<!-- /example -->

## Control overflow

[Complete control program](../examples/control_overflow.rb). It needs tmux 3.7
or newer and demonstrates the refusal on older daemons. A slow reliable
subscriber fails explicitly; a tail subscriber reports a gap and replies
continue to drain.

<!-- example: control_overflow/main -->
```ruby
server.open_control(session: session.ref) do |control|
  control.exchange("display-message -p ready", timeout: 0.5)
  reliable = control.subscribe(max_events: 1, max_bytes: 1024)
  tail = control.subscribe(mode: :tail, max_events: 1, max_bytes: 1024)
  3.times { |index| window.rename("event#{index}") }
  reply = control.exchange("display-message -p alive", timeout: 0.5)
  Example.check(reply.blocks.last.body == "alive\n", "slow reader blocked commands")
  Example.check(reply.attribution == :boundary_window, "reply overclaims attribution")
  Example.check(reliable.diagnostics.fetch(:overflowed), "overflow is missing from diagnostics")
  Example.check(control.diagnostics.fetch(:retained_reply_bytes).zero?, "consumed reply remains retained")
  reliable.next(timeout: 0.5)
  Example.raises(LibTmux::SubscriptionOverflow) { reliable.next(timeout: 0.5) }
  gap = tail.next(timeout: 0.5)
  Example.check(gap.kind == :gap && gap.dropped_bytes.positive?, "tail hid lost bytes")
end
```
<!-- /example -->

## Failure inside a group

[Complete group program](../examples/failed_group.rb). The first mutation
survives a later failure. A separate read establishes the missing later effect;
the group result does not invent statuses for its members.

<!-- example: failed_group/main -->
```ruby
group = server.run_group([
  ["set-option", "-g", "@before", "retained"],
  ["select-pane", "-t", "%4294967294"],
  ["set-option", "-g", "@after", "not-executed"]
])
Example.check(!group.success?, "failing group succeeded")
Example.check(group.steps.all? { |step| step.fetch(:outcome) == :unknown }, "invented per-step status")
Example.check(server.options(scope: :session).get("@before").raw == "retained", "earlier effect rolled back")
Example.check(server.options(scope: :session).list.none? { |option| option.name == "@after" }, "later step executed")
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

[Complete MCP program](../examples/mcp_protocol.rb). Real pipe frames exercise
discovery, snapshot reads, default mutation denial and cancellation of an
application-owned wait. That wait is a transport probe, not a tmux tool.

<!-- example: mcp_protocol/main -->
```ruby
application = LibTmux::MCP::Application.new(server: scope.server, endpoint_name: "example")
sdk = application.sdk_server
input, client_input = IO.pipe
client_output, output = IO.pipe
transport = LibTmux::MCP::StdioTransport.new(server: sdk, parent: parent, input: input, output: output)
runner = parent.async { transport.run }
```
<!-- /example -->

The installed executable also runs the create, send, close and authored-run
tools. The program enrolls a zsh pane, runs a script in it, and checks binary
stderr and the exit status. It then closes stdin and checks that the enrollment
file is gone and the borrowed daemon survives. Without native process
identity, it checks the refusal instead.

The example gives initialization, later replies and EOF shutdown their own
deadlines. A missed reply names the request stage and whether the executable
is still running.

<!-- example: mcp_protocol/cli -->
```ruby
executable = Gem.bin_path("libtmux-mcp", "libtmux-mcp")
Open3.popen3(Gem.ruby, "-W:no-experimental", executable, "--socket", server.endpoint.socket_path,
  "--tmux", Example.executable, "--endpoint", "installed", "--enable-tool", "tmux_create", "--enable-tool", "tmux_send",
  "--enable-tool", "tmux_close", "--enable-tool", "tmux_run", *enrollment_arguments) do |input, output, errors, process|
  reader = Example::FrameReader.new(output, child: process)
  request = lambda do |id, method, params = {}, timeout: Example::MCP_RESPONSE_TIMEOUT|
    input.write(JSON.generate({jsonrpc: "2.0", id: id, method: method, params: params}) + "\n")
    stage = "installed MCP #{method} (request #{id})"
    response = JSON.parse(reader.read(stage, timeout: timeout))
    Example.check(response.fetch("id") == id, "#{stage} returned a different request ID")
    response.fetch("result")
  end
  request.call(1, "initialize", {protocolVersion: "2025-11-25", capabilities: {},
    clientInfo: {name: "recipe", version: "1"}}, timeout: Example::MCP_STARTUP_TIMEOUT)
  input.write(JSON.generate({jsonrpc: "2.0", method: "notifications/initialized"}) + "\n")
  names = request.call(2, "tools/list").fetch("tools").map { |tool| tool.fetch("name") }
  Example.check(names.sort == %w[tmux_capabilities tmux_close tmux_create tmux_run tmux_send tmux_snapshot], "tool policy differs")
  created = request.call(3, "tools/call", {name: "tmux_create", arguments: {
    kind: "session", name: "via-protocol", argv: ["/bin/cat"]}}).fetch("structuredContent")
  Example.check(created.fetch("ok"), "protocol creation failed")
  data = created.fetch("data")
  pane = data.fetch("created").find { |ref| ref.fetch("kind") == "pane" }
  sent = request.call(4, "tools/call", {name: "tmux_send", arguments: {
    target: pane, input: {type: "text", text: "literal;"}}}).fetch("structuredContent")
  Example.check(sent.fetch("data").fetch("completion") == "dispatch_only", "send claimed shell completion")
  target = pane
  if channel
    Example.check(File.stat(setup).mode & 0o777 == 0o600, "enrollment setup permissions differ")
    channel.puts(setup)
    message = shell_reader.read("shell enrollment acknowledgement", timeout: Example::MCP_RESPONSE_TIMEOUT)
    Example.check(message == "ready", "shell enrollment was not acknowledged")
    target = pane.merge("id" => shell_pane.id)
  end
  script = 'printf "%s:%s" "$EXAMPLE_CONTEXT" "$TMUX_PANE"; printf "\\000\\377" >&2; exit 9'
  run = request.call(5, "tools/call", {name: "tmux_run", arguments: {
    target: target, script: script, stdout_limit: 128, stderr_limit: 2}}).fetch("structuredContent")
  if channel
    Example.check(run.fetch("ok"), "installed authored run failed")
    result = run.fetch("data")
    Example.check(result.fetch("stdout").fetch("data") == "installed:#{shell_pane.id}", "authored shell context differs")
    Example.check(result.fetch("stderr") == {"encoding" => "base64", "data" => "AP8=", "bytes" => 2, "truncated" => false}, "authored bytes differ")
    Example.check(result.fetch("completion") == {"state" => "exited", "exit_status" => 9, "signal" => nil}, "native completion differs")
    Example.check(result.fetch("authorization").fetch("state") == "authorized", "authorization receipt missing")
  else
    Example.check(run.dig("error", "code") == "unsupported" && run.dig("error", "delivery") == "not_sent", "unsupported enrollment did not refuse")
  end
  closed = request.call(6, "tools/call", {name: "tmux_close", arguments: {target: data.fetch("entity")}})
  Example.check(closed.fetch("structuredContent").fetch("ok"), "protocol close failed")
  input.close
  Example.check(process.join(Example::MCP_SHUTDOWN_TIMEOUT), "installed MCP did not exit after EOF")
  Example.check(process.value.success? && errors.read_nonblock(1, exception: false).nil?, "MCP executable failed")
  Example.check(!File.exist?(setup), "enrollment setup survived EOF")
ensure
  Example.reap_protocol_child(input, process)
end
```
<!-- /example -->

## Workspace plan, load and failure

[Complete workspace program](../examples/workspace_apply.rb) applies the
[configuration](../examples/workspace.yaml), then shows partial failure and
guarded compensation when a layout exceeds the pane space. It also runs the
installed CLI's validate, plan and load.

<!-- example: workspace_apply/main -->
```ruby
workspace = LibTmux::Workspace.load(File.join(__dir__, "workspace.yaml"))
plan = workspace.plan(snapshot: server.snapshot)
Example.check(server.list_sessions.size == 1, "planning changed tmux")
result = plan.apply(server: server)
Example.check(result.success?, "workspace apply failed")
Example.check(result.effects.any? { |effect| effect.outcome == :dispatch_only }, "shell dispatch overclaims completion")
crowded = LibTmux::Workspace.parse(JSON.generate({
  session_name: "crowded", windows: [{window_name: "small", panes: Array.new(40) { {} }}]
}), format: :json, base_directory: __dir__)
error = Example.raises(LibTmux::Workspace::ApplyError) do
  crowded.plan.apply(server: server, compensate: true)
end
Example.check(!error.result.created_refs.empty?, "failure lost partial creation ledger")
Example.check(error.result.compensation == :completed, "owned compensation failed")
Example.check(server.list_sessions.map(&:ref).include?(borrowed.ref), "borrowed session was removed")
```
<!-- /example -->
