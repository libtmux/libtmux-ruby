---
title: tmux MCP server for Ruby
description: Run the libtmux-mcp server with an explicit tmux endpoint and tool policy.
port: ruby
product: mcp
sidebar:
  label: Overview
  order: 0
cards:
  - label: Install
    href: '#install'
    body: Configure an MCP client to launch the Ruby server.
  - label: Tools
    href: ./tools/
    body: The actual wire schemas and per-tool policy.
  - label: Guides
    href: ./guides/
    body: Connect a client to a private tmux server.
  - label: Topics
    href: ./topics/
    body: Captures, cursors, references, and tool policy.
  - label: Examples
    href: ./examples/
    body: Run a client launcher or embed the MCP application.
  - label: Language API
    href: ./reference/
    body: The Ruby embedding surface.
---

`libtmux-mcp` exposes one tmux server over MCP standard input and output.
Requiring `libtmux/mcp` starts no server. The installed `libtmux-mcp`
executable owns the protocol transport and borrows the tmux server at the
selected socket. With `--start-session NAME`, it starts a server there when
none answers and stops that server at exit unless `--keep` is passed. See
[Let the command start the server](./guides/connect-client/#let-the-command-start-the-server).

The default catalog contains `tmux_capabilities` and `tmux_snapshot`.
Observation and mutation tools are opt-in, so a client cannot acquire them by
calling an undisclosed name.

The server requires Ruby 3.3 or newer. Strong process tracking for waits and
authored runs requires tmux 3.3a or newer plus native process identity support.
The [MCP server guide](./source-guide/) covers the server's own source documentation.
