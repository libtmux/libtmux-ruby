---
title: Connect a Ruby MCP client
description: Launch the Ruby MCP server on a private or named tmux socket, inspect the default tools, and close the MCP server with the client.
port: ruby
product: mcp
equivalence: mcp-client-setup
sidebar:
  label: Connect a client
  group: Guides
  order: 10
---

Let your MCP client launch the Ruby server on a private tmux socket. The
launcher below creates one `mcp-example` session, offers capability discovery
and metadata snapshots, and stops its owned tmux daemon when the client closes
the connection. To use a named socket instead,
[start a named server](#start-a-named-server-without-a-launcher) for the
executable to borrow, or
[let the executable start one](#let-the-command-start-the-server).

## Prepare the project

Use Ruby 3.3 or newer with its development headers, Bundler, a C compiler and
Make, and tmux 3.3a or newer on a Unix host. The bundle includes native
extensions such as `io-event`, `json`, and `fiddle`. This recipe installs
`libtmux-mcp` 0.1.3, the release whose MCP contract is documented here.

Create an empty directory:

```console
$ mkdir ruby-mcp-client && cd ruby-mcp-client
```

Save the dependency file:

```ruby title="Gemfile"
source "https://rubygems.org"

gem "libtmux-mcp", "0.1.3"
```

Install the gems into the project:

```console
$ bundle config set --local path vendor/bundle &&
  bundle install
```

This installs `libtmux-mcp` with the matching `libtmux` and `libtmux-async`
gems. The launcher below selects this directory's `Gemfile`, so the client's
working directory does not affect which gems it loads.

## Save the launcher

Save this complete program as `run-mcp.rb` in the project directory:

```ruby title="run-mcp.rb"
# frozen_string_literal: true

ENV["BUNDLE_GEMFILE"] = File.expand_path("Gemfile", __dir__)
require "bundler/setup"
require "libtmux/mcp/cli"

def describe_failure(error)
  details = ["#{error.class}: #{error.message}"]
  if error.is_a?(LibTmux::Error)
    details.concat(error.cleanup_errors.map { |message| "Cleanup: #{message}" })
  end
  details.join("\n")
end

server = nil
failures = []
begin
  server = LibTmux::Server.start(timeout: 5.0)
  server.new_session(name: "mcp-example", command: ["/bin/cat"], timeout: 5.0)
  status = LibTmux::MCP::CLI.run([
    "--socket", server.endpoint.socket_path,
    "--endpoint", "docs",
    "--timeout", "5"
  ])
  failures << "MCP stopped with status #{status}" unless status.zero?
rescue StandardError => error
  failures << describe_failure(error)
ensure
  begin
    server&.close
  rescue StandardError => error
    failures << "Cleanup failed: #{describe_failure(error)}"
  end
end
abort failures.join("\n") unless failures.empty?
```

`Server.start` owns a new socket directory and foreground daemon with an empty
tmux configuration. It starts no session by itself; `new_session` creates the
example's pane running `cat`. Closing this owned server stops its daemon.
The MCP command borrows that endpoint and closes its own clients when stdin
ends. The outer launcher then closes the daemon it created.

The five-second startup deadline, five-second session-creation deadline, and
five-second MCP request deadline govern separate operations. The server keeps
serving while the client remains connected. Diagnostics go to stderr; stdout
contains MCP messages only. Operation and cleanup failures are both reported.

Run it directly to check startup:

```console
$ ruby -W:no-experimental run-mcp.rb
```

It waits for a client. Send EOF to close it. The Ruby option suppresses the
experimental [`IO::Buffer`](https://docs.ruby-lang.org/en/4.0/IO/Buffer.html)
warning that Ruby 4.0 prints; it does not suppress exceptions.

## Configure a client

For a client that accepts an `mcpServers` configuration, generate the entry
using this project's absolute launcher path and the current Ruby executable:

```console
$ ruby -rjson -rrbconfig -e '
  puts JSON.pretty_generate(
    "mcpServers" => {
      "tmux-ruby" => {
        "command" => RbConfig.ruby,
        "args" => ["-W:no-experimental", File.expand_path("run-mcp.rb")]
      }
    }
  )
'
```

Add that entry to the client's existing configuration and reconnect. Other
clients ask for a command and argument list separately; use the same values.
The client needs tmux available on its process `PATH`. If its environment
cannot find the intended executable, give the launcher an absolute `executable:`
argument in `Server.start` and pass that same path with the MCP CLI's `--tmux`
option.

## Verify the connection

List the tools. The default catalog contains exactly `tmux_capabilities` and
`tmux_snapshot`. Capture, wait, create, send, close, and authored-run tools are
absent until explicitly enabled.

Call `tmux_capabilities` with an empty argument object. Its successful
`structuredContent` has `ok: true`; `data.endpoint` is `docs`. That alias labels
discovery and resource URIs. The `--socket` argument selects the actual daemon.

Call `tmux_snapshot` with this argument object:

```json
{"entity": "session"}
```

The successful result has one item in [`structuredContent.data.items`](../../tools/tmux_snapshot/). Its
`fields.name` is `mcp-example`, and its `ref` includes the session identity and
server generation. Check `ok` before reading successful data; a JSON-RPC
response alone does not establish that the tool succeeded.

Close the MCP connection. The launcher exits, stops its private daemon, and
removes its owned socket directory. Reconnecting runs the launcher again and
creates a fresh session, so do not reuse references from the previous server.

## Start a named server without a launcher

To give the agent a named socket instead of the launcher's, start a server on
it with a session named `work`:

```console
$ tmux -L libtmux-docs new-session -d -s work
```

Then run the `libtmux-mcp` executable from this project. It borrows that
server:

```console
$ bundle exec libtmux-mcp --socket-name libtmux-docs
```

Like the launcher, it serves MCP on stdin and stdout until EOF. It then closes
its own clients and leaves the server running. With no server on that socket,
the command exits with status 1.

Keep the socket name in the command. Without `--socket`, `--socket-name`,
`LIBTMUX_SOCKET_PATH`, or `LIBTMUX_SOCKET`, the executable borrows the server
`TMUX` names or tmux's default socket, where your own sessions usually run.

An MCP client starts the command from its own working directory. There
`bundle exec` finds no `Gemfile`, or another project's, which may lack
`libtmux-mcp` 0.1.3. The entry below runs the current Ruby with Bundler's
`bundle` script, wherever that Ruby installed it, and sets `BUNDLE_GEMFILE` to
this project's `Gemfile`, as the launcher does for itself. The script's path
includes Bundler's version, so generate the entry again after you update Ruby
or Bundler.

On Ruby 4.0, Ruby prints an experimental-feature warning when `libtmux-mcp`
starts. The launcher's entry passes `-W:no-experimental` to hide it, and this
entry's `RUBYOPT` carries the same option.

Generate the entry from the project directory:

```console
$ ruby -rjson -rrbconfig -e '
  puts JSON.pretty_generate(
    "mcpServers" => {
      "tmux-ruby-agent" => {
        "command" => RbConfig.ruby,
        "args" => [
          Gem.bin_path("bundler", "bundle"),
          "exec", "libtmux-mcp",
          "--socket-name", "libtmux-docs"
        ],
        "env" => {
          "BUNDLE_GEMFILE" => File.expand_path("Gemfile"),
          "RUBYOPT" => "-W:no-experimental"
        }
      }
    }
  )
'
```

Add it to the client's configuration as in
[Configure a client](#configure-a-client).

To use the MCP overview's [install panel](../../#install) in this project
instead of this entry, run only its `bundle binstubs` step, since this
`Gemfile` already lists `libtmux-mcp` and the server is already running. The
binstub adds `bin/libtmux-mcp` and needs no `BUNDLE_GEMFILE`, but on Ruby 4.0 it
prints the warning this entry's `RUBYOPT` hides.

## Let the command start the server

With `--start-session work`, the command starts a server when none answers on
the socket. A server that already answers is borrowed as it is.

If the server from the previous section is still running, stop it with
`tmux -L libtmux-docs kill-server`; otherwise the command borrows it. Then run:

```console
$ bundle exec libtmux-mcp --socket-name libtmux-docs --start-session work
```

The server it starts has an empty configuration and a `work` session running
your default shell. That server inherits the environment `libtmux-mcp` runs
with. Under `bundle exec` that includes `BUNDLE_GEMFILE`, `RUBYOPT`,
`GEM_HOME` and `PATH`, so a Ruby or `bundle` command in any pane uses this
project's bundle. At exit the command stops that server, even when another
client has borrowed it since, unless `--keep` is passed.

If you enable `tmux_create` (`--enable-tool tmux_create`), a pane it creates
has the bundle's bin directory first in `PATH`, whoever started the server,
because tmux gives a new pane the `PATH` of the tmux command that creates it.

If the command borrowed the server or was given `--keep`, the server keeps
running after the command exits. Stop it when the agent no longer needs it:

```console
$ tmux -L libtmux-docs kill-server
```

## Connect to a server your application owns

When the application already owns a tmux daemon, use the installed
`libtmux-mcp` executable with one explicit `--socket PATH` or `--socket-name NAME`
selector. It borrows the daemon: EOF closes the MCP clients without stopping
that daemon. The application's lifecycle remains responsible for it.

[Tool reference](../../tools/) describes the argument and result schemas.
[Source-owned MCP guide](../../source-guide/) explains policy, observation and
shell enrollment. The [CLI implementation](https://github.com/libtmux/libtmux-ruby/blob/cf70dd4a8301460f64d8e0fa14ed5e875757b518/gems/libtmux-mcp/lib/libtmux/mcp/cli.rb)
and [owned-server implementation](https://github.com/libtmux/libtmux-ruby/blob/cf70dd4a8301460f64d8e0fa14ed5e875757b518/gems/libtmux/lib/libtmux/owned.rb)
define these lifecycle boundaries.
