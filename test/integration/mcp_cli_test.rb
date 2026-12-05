# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/stub_executable"
require_relative "../support/tmux_fixture"
require_relative "../../examples/support"
require "libtmux/mcp/cli"
require "stringio"
require "socket"
require "shellwords"
require "open3"
require "tmpdir"

class McpCLIIntegrationTest < Minitest::Test
  # The child sends a valid reply after the old readiness limit.
  def test_late_initialize_and_next_reply_keep_their_request_ids
    with_protocol_peer(<<~RUBY) do |input, output, child|
      STDOUT.sync = true
      exit unless STDIN.gets
      sleep 0.8
      puts '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25"}}'
      exit unless STDIN.gets
      puts '{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}'
      STDIN.read
    RUBY
      send_frame(input, id: 1, method: "initialize")
      assert_equal 1, frame(output, "initialize").fetch("id")
      send_frame(input, id: 2, method: "tools/list")
      assert_equal 2, frame(output, "tools/list").fetch("id")
      input.close
      assert child.join(2), "protocol peer did not exit on EOF"
      assert child.value.success?
    end
  end

  def test_silent_initialize_names_the_stage_that_expired
    with_protocol_peer("STDIN.read") do |input, output, child|
      send_frame(input, id: 1, method: "initialize")
      error = assert_raises(Minitest::Assertion) { frame(output, "initialize", timeout: 0.1) }
      assert_match(/MCP initialize .* after \d+\.\d+s/, error.message)
      assert child.alive?
    end
  end

  def test_explicit_enrollment_file_serves_protocol_and_retires_pending_accept_on_eof
    LibTmuxTest::TmuxFixture.open do |fixture|
      LibTmux::Server.open(
        socket_path: fixture.socket_path,
        executable: fixture.executable
      ) do |server|
        pane = server.list_panes.first
        setup = File.join(File.dirname(fixture.socket_path), "enroll shell's setup.zsh")
        reader, input = IO.pipe
        output, writer = IO.pipe
        errors = StringIO.new
        publications = []
        trace =
          TracePoint.new(:c_call) do |event|
            if event.method_id == :write && event.self.is_a?(File) &&
                 File.dirname(event.self.path) == File.dirname(setup)
              publications << File.exist?(setup)
            end
          end
        trace.enable
        worker =
          Thread.new do
            LibTmux::MCP::CLI.run(
              [
                "--socket",
                fixture.socket_path,
                "--tmux",
                fixture.executable,
                "--enable-tool",
                "tmux_run",
                "--enroll-pane",
                "#{pane.id}=#{setup}"
              ],
              input: reader,
              out: writer,
              err: errors
            )
          ensure
            writer.close
          end
        begin
          send_frame(
            input,
            id: 1,
            method: "initialize",
            params: {
              protocolVersion: "2025-11-25",
              capabilities: {
              },
              clientInfo: {
                name: "test",
                version: "1"
              }
            }
          )
          initialized = frame(output, "initialize")
          trace.disable
          assert_equal "2025-11-25", initialized.dig("result", "protocolVersion")
          assert_equal [false],
                       publications,
                       "setup was visible before its complete source command was written"
          assert_equal 0o600, File.stat(setup).mode & 0o777
          source = File.read(setup)
          assert_equal 1, source.lines.length
          words = Shellwords.split(source)
          assert_equal "source", words.first
          assert_equal 7, words.length
          assert File.file?(words[1])
          assert File.socket?(words[2])
          input.close
          assert worker.join(0.5), "pending shell enrollment prevented EOF retirement"
          assert_equal 0, worker.value, errors.string
          refute File.exist?(setup)
          refute File.exist?(words[2])
          assert_empty errors.string
          assert fixture.tmux("has-session").last.success?
        ensure
          trace.disable
          input.close unless input.closed?
          worker.join(0.5)
          worker.raise(Interrupt) if worker.alive?
          worker.join(0.5)
          [reader, output, writer].each { |io| io.close unless io.closed? }
        end
      end
    end
  end

  def test_cli_serves_real_protocol_and_eof_preserves_the_borrowed_daemon
    LibTmuxTest::TmuxFixture.open do |fixture|
      reader, input = IO.pipe
      output, writer = IO.pipe
      errors = StringIO.new
      application_closes = []
      trace =
        TracePoint.new(:call) do |event|
          if event.defined_class == LibTmux::MCP::Application && event.method_id == :close
            application_closes << Fiber.scheduler
          end
        end
      worker =
        Thread.new do
          LibTmux::MCP::CLI.run(
            ["--socket", fixture.socket_path, "--endpoint", "test"],
            input: reader,
            out: writer,
            err: errors
          )
        end
      begin
        send_frame(
          input,
          id: 1,
          method: "initialize",
          params: {
            protocolVersion: "2025-11-25",
            capabilities: {
            },
            clientInfo: {
              name: "test",
              version: "1"
            }
          }
        )
        assert_equal "2025-11-25", frame(output, "initialize").dig("result", "protocolVersion")
        send_frame(input, method: "notifications/initialized")
        send_frame(input, id: 2, method: "tools/list")
        tools = frame(output, "tools/list").fetch("result").fetch("tools")
        assert_equal %w[tmux_capabilities tmux_snapshot], tools.map { |tool| tool.fetch("name") }
        tools.each do |tool|
          assert_equal(
            { "toolset" => "inspect", "processReach" => "none", "tmuxEffects" => ["observe"] },
            tool.dig("_meta", "com.git-pull.libtmux-mcp/capability"),
            "#{tool.fetch("name")} capability on the wire"
          )
        end
        send_frame(
          input,
          id: 3,
          method: "tools/call",
          params: {
            name: "tmux_capabilities",
            arguments: {
            }
          }
        )
        result = frame(output, "tmux_capabilities").dig("result", "structuredContent")
        assert result.fetch("ok")
        assert_equal "test", result.fetch("data").fetch("endpoint")
        trace.enable
        input.close
        assert worker.join(0.5), "MCP CLI did not retire after EOF"
        assert_equal 0, worker.value
        assert_equal 1, application_closes.length
        refute_nil application_closes.first
        assert_empty errors.string
        assert fixture.tmux("has-session").last.success?
      ensure
        trace.disable
        input.close unless input.closed?
        worker.join(0.5)
        worker.raise(Interrupt) if worker.alive?
        worker.join(0.5)
        [reader, output, writer].each { |io| io.close unless io.closed? }
      end
    end
  end

  def test_cli_without_a_socket_flag_serves_the_server_the_environment_names
    LibTmuxTest::TmuxFixture.open do |fixture|
      reader, input = IO.pipe
      output, writer = IO.pipe
      errors = StringIO.new
      # An unnamed socket would land in the fixture's directory, where no server runs.
      environment = {
        "LIBTMUX_SOCKET_PATH" => fixture.socket_path,
        "TMUX_TMPDIR" => File.dirname(fixture.socket_path)
      }
      worker =
        Thread.new do
          LibTmux::MCP::CLI.run(
            %w[--endpoint test],
            input: reader,
            out: writer,
            err: errors,
            environment: environment
          )
        end
      begin
        send_frame(
          input,
          id: 1,
          method: "initialize",
          params: {
            protocolVersion: "2025-11-25",
            capabilities: {
            },
            clientInfo: {
              name: "test",
              version: "1"
            }
          }
        )
        assert_equal "2025-11-25", frame(output, "initialize").dig("result", "protocolVersion")
        send_frame(input, method: "notifications/initialized")
        send_frame(
          input,
          id: 2,
          method: "tools/call",
          params: {
            name: "tmux_capabilities",
            arguments: {
            }
          }
        )
        result = frame(output, "tmux_capabilities").dig("result", "structuredContent")
        assert result.fetch("ok"), result.inspect
        assert_equal "test", result.fetch("data").fetch("endpoint")
        input.close
        assert worker.join(0.5), "MCP CLI did not retire after EOF"
        assert_equal 0, worker.value, errors.string
        assert_empty errors.string
        assert fixture.tmux("has-session").last.success?
      ensure
        input.close unless input.closed?
        worker.join(0.5)
        worker.raise(Interrupt) if worker.alive?
        worker.join(0.5)
        [reader, output, writer].each { |io| io.close unless io.closed? }
      end
    end
  end

  def test_cli_without_a_socket_flag_or_server_refuses_to_start_one
    Dir.mktmpdir("libtmux-ruby-cli-") do |directory|
      reader, input = IO.pipe
      output, writer = IO.pipe
      errors = StringIO.new
      begin
        status =
          LibTmux::MCP::CLI.run(
            [],
            input: reader,
            out: writer,
            err: errors,
            environment: {
              "TMUX_TMPDIR" => directory
            }
          )
        assert_equal 1, status
        assert_includes errors.string, "MCP execution failed"
        assert_empty Dir
                       .glob(File.join(directory, "**", "*"), File::FNM_DOTMATCH)
                       .select { |path| File.socket?(path) }
      ensure
        [reader, input, output, writer].each { |io| io.close unless io.closed? }
      end
    end
  end

  def test_existing_setup_file_or_symlink_is_preserved_when_enrollment_startup_fails
    LibTmuxTest::TmuxFixture.open do |fixture|
      LibTmux::Server.open(
        socket_path: fixture.socket_path,
        executable: fixture.executable
      ) do |server|
        pane = server.list_panes.first
        other = pane.split(direction: :horizontal, command: ["cat"])
        provisional = File.join(File.dirname(fixture.socket_path), "provisional-setup")
        original = File.join(File.dirname(fixture.socket_path), "private-existing")
        link = File.join(File.dirname(fixture.socket_path), "private-link")
        File.write(original, "preserve this file\n")
        File.symlink(original, link)
        [original, link].each do |path|
          reader, input = IO.pipe
          output, writer = IO.pipe
          errors = StringIO.new
          status =
            LibTmux::MCP::CLI.run(
              [
                "--socket",
                fixture.socket_path,
                "--tmux",
                fixture.executable,
                "--enable-tool",
                "tmux_run",
                "--enroll-pane",
                "#{pane.id}=#{provisional}",
                "--enroll-pane",
                "#{other.id}=#{path}"
              ],
              input: reader,
              out: writer,
              err: errors
            )
          assert_equal 1, status
          assert_equal "preserve this file\n", File.read(original)
          assert File.symlink?(link)
          refute File.exist?(provisional), "earlier setup survived failed enrollment startup"
          assert_empty Dir[File.join(File.dirname(fixture.socket_path), ".libtmux-ruby-shell-*")]
          refute_includes errors.string, "private-"
          writer.close
          assert_empty output.read
          assert fixture.tmux("has-session").last.success?
        ensure
          [reader, input, output, writer].each { |io| io.close unless io.closed? }
        end
      end
    end
  end

  def test_explicitly_sourced_cli_setup_runs_a_script_through_the_protocol
    LibTmuxTest::TmuxFixture.open do |fixture|
      directory = File.dirname(fixture.socket_path)
      setup = File.join(directory, "source this setup.zsh")
      listener = UNIXServer.new(File.join(directory, "shell-ready"))
      File.write(File.join(directory, ".zshrc"), <<~ZSH)
        zmodload zsh/net/socket || exit 80
        zsocket '#{listener.path}' || exit 81
        typeset -g test_control=$REPLY
        print -r -- initializing >&$test_control
        IFS= read -r setup_file <&$test_control
        source "$setup_file" || exit 82
        export LIBTMUX_CLI_CONTEXT=literal-context
        PS1=''
        test_ready() { print -r -- ready >&$test_control }
        zle -N zle-line-init test_ready
      ZSH
      LibTmux::Server.open(
        socket_path: fixture.socket_path,
        executable: fixture.executable
      ) do |server|
        pane =
          server
            .new_session(
              name: "cli-shell",
              command: ["/usr/bin/env", "ZDOTDIR=#{directory}", "/bin/zsh", "-d", "-i"]
            )
            .list_panes
            .first
        assert listener.wait_readable(Example::MCP_STARTUP_TIMEOUT), "owned shell did not connect"
        channel = listener.accept
        assert_equal "initializing",
                     line(
                       channel,
                       "owned shell initialization",
                       timeout: Example::MCP_STARTUP_TIMEOUT
                     )
        reader, input = IO.pipe
        output, writer = IO.pipe
        errors = StringIO.new
        worker =
          Thread.new do
            LibTmux::MCP::CLI.run(
              [
                "--socket",
                fixture.socket_path,
                "--tmux",
                fixture.executable,
                "--enable-tool",
                "tmux_run",
                "--enroll-pane",
                "#{pane.id}=#{setup}"
              ],
              input: reader,
              out: writer,
              err: errors
            )
          ensure
            writer.close
          end
        begin
          send_frame(
            input,
            id: 1,
            method: "initialize",
            params: {
              protocolVersion: "2025-11-25",
              capabilities: {
              },
              clientInfo: {
                name: "test",
                version: "1"
              }
            }
          )
          assert_equal "2025-11-25", frame(output, "initialize").dig("result", "protocolVersion")
          send_frame(input, method: "notifications/initialized")
          channel.puts(setup)
          assert_equal "ready",
                       line(
                         channel,
                         "shell enrollment acknowledgement",
                         timeout: Example::MCP_RESPONSE_TIMEOUT
                       )
          send_frame(
            input,
            id: 2,
            method: "tools/call",
            params: {
              name: "tmux_capabilities",
              arguments: {
              }
            }
          )
          capabilities =
            frame(output, "tmux_capabilities").dig("result", "structuredContent", "data")
          target = {
            generation: capabilities.fetch("server_identity").fetch("generation"),
            kind: "pane",
            id: pane.id
          }
          script = 'printf "%s:%s" "$LIBTMUX_CLI_CONTEXT" "$TMUX_PANE"; printf "\\377" >&2; exit 9'
          send_frame(
            input,
            id: 3,
            method: "tools/call",
            params: {
              name: "tmux_run",
              arguments: {
                target: target,
                script: script
              }
            }
          )
          response = frame(output, "first tmux_run").dig("result", "structuredContent")
          assert response.fetch("ok"), response.inspect
          result = response.fetch("data")
          assert_equal "literal-context:#{pane.id}", result.fetch("stdout").fetch("data")
          assert_equal(
            { "encoding" => "base64", "data" => "/w==", "bytes" => 1, "truncated" => false },
            result.fetch("stderr")
          )
          assert_equal(
            { "state" => "exited", "exit_status" => 9, "signal" => nil },
            result.fetch("completion")
          )
          assert_equal "authorized", result.fetch("authorization").fetch("state")
          send_frame(
            input,
            id: 4,
            method: "tools/call",
            params: {
              name: "tmux_run",
              arguments: {
                target: target,
                script: "printf ready",
                stdout_limit: 8,
                stderr_limit: 0
              }
            }
          )
          repeated = frame(output, "second tmux_run").dig("result", "structuredContent")
          assert repeated.fetch("ok"), repeated.inspect
          assert_equal "ready", repeated.fetch("data").fetch("stdout").fetch("data")
          refute_equal result.fetch("authorization").fetch("run_id"),
                       repeated.fetch("data").fetch("authorization").fetch("run_id")
          input.close
          assert worker.join(0.5), "enrolled CLI did not retire after EOF"
          assert_equal 0, worker.value, errors.string
          assert_empty errors.string
          refute File.exist?(setup)
          assert_empty Dir[File.join(directory, ".libtmux-ruby-shell-*")]
          assert server.run(%w[has-session -t cli-shell]).success?
          assert_empty server.list_clients
        ensure
          input.close unless input.closed?
          worker.join(0.5)
          worker.raise(Interrupt) if worker.alive?
          worker.join(0.5)
          [reader, input, output, writer, channel].compact.each { |io| io.close unless io.closed? }
        end
      end
    ensure
      listener&.close
    end
  end

  # --start-session runs tmux itself, so the panes it creates would run the
  # login shell of whoever runs the suite; /bin/sh keeps them quiet.
  def with_plain_shell
    saved = ENV.fetch("SHELL", nil)
    ENV["SHELL"] = "/bin/sh"
    yield
  ensure
    saved ? ENV["SHELL"] = saved : ENV.delete("SHELL")
  end

  def tmux_at(socket, *arguments)
    output, status =
      Open3.capture2e(
        { "TMUX" => nil, "TMUX_PANE" => nil },
        ENV.fetch("LIBTMUX_TEST_TMUX", "tmux"),
        "-S",
        socket,
        *arguments
      )
    [output, status]
  end

  # Runs the CLI on pipes until the block ends, then closes its input and returns its status.
  def serve_cli(arguments, environment: {})
    reader, input = IO.pipe
    output, writer = IO.pipe
    errors = StringIO.new
    worker =
      Thread.new do
        LibTmux::MCP::CLI.run(
          arguments,
          input: reader,
          out: writer,
          err: errors,
          environment: environment
        )
      ensure
        writer.close
      end
    begin
      send_frame(
        input,
        id: 1,
        method: "initialize",
        params: {
          protocolVersion: "2025-11-25",
          capabilities: {
          },
          clientInfo: {
            name: "test",
            version: "1"
          }
        }
      )
      assert_equal "2025-11-25", frame(output, "initialize").dig("result", "protocolVersion")
      send_frame(input, method: "notifications/initialized")
      yield
      input.close
      assert worker.join(5), "MCP CLI did not retire after EOF"
      [worker.value, errors.string]
    ensure
      input.close unless input.closed?
      worker.join(0.5)
      worker.raise(Interrupt) if worker.alive?
      worker.join(0.5)
      [reader, output, writer].each { |io| io.close unless io.closed? }
    end
  end

  def test_start_session_starts_the_server_it_serves_and_eof_stops_it
    with_plain_shell do
      Dir.mktmpdir("libtmux-ruby-start-") do |directory|
        socket = File.join(directory, "tmux-#{Process.uid}", "agent")
        arguments = [
          "--socket-name",
          "agent",
          "--start-session",
          "work",
          "--tmux",
          ENV.fetch("LIBTMUX_TEST_TMUX", "tmux")
        ]
        status, errors =
          serve_cli(arguments, environment: { "TMUX_TMPDIR" => directory }) do
            names, = tmux_at(socket, "list-sessions", "-F", "\#{session_name}")
            assert_equal "work\n", names
          end
        assert_equal 0, status, errors
        assert_empty errors
        assert_match(
          /no server running|error connecting/,
          tmux_at(socket, "list-sessions").first,
          "EOF left the server it started"
        )
      end
    end
  end

  def test_keep_leaves_the_server_it_started_running_after_eof
    with_plain_shell do
      Dir.mktmpdir("libtmux-ruby-start-") do |directory|
        socket = File.join(directory, "tmux-#{Process.uid}", "agent")
        arguments = [
          "--socket-name",
          "agent",
          "--start-session",
          "work",
          "--keep",
          "--tmux",
          ENV.fetch("LIBTMUX_TEST_TMUX", "tmux")
        ]
        begin
          status, errors = serve_cli(arguments, environment: { "TMUX_TMPDIR" => directory }) { nil }
          assert_equal 0, status, errors
          assert_equal "work\n", tmux_at(socket, "list-sessions", "-F", "\#{session_name}").first
        ensure
          tmux_at(socket, "kill-server")
        end
      end
    end
  end

  def test_start_session_borrows_a_server_that_already_answers_and_leaves_it_alone
    LibTmuxTest::TmuxFixture.open do |fixture|
      arguments = [
        "--socket",
        fixture.socket_path,
        "--start-session",
        "work",
        "--tmux",
        fixture.executable
      ]
      status, errors =
        serve_cli(arguments) do
          assert_equal "fixture\n", fixture.tmux("list-sessions", "-F", "\#{session_name}").first
        end
      assert_equal 0, status, errors
      assert_equal "fixture\n", fixture.tmux("list-sessions", "-F", "\#{session_name}").first
    end
  end

  def test_start_session_reports_a_server_tmux_could_not_start
    with_plain_shell do
      Dir.mktmpdir("libtmux-ruby-start-") do |directory|
        reader, input = IO.pipe
        output, writer = IO.pipe
        errors = StringIO.new
        socket = File.join(directory, "missing", "socket")
        status =
          LibTmux::MCP::CLI.run(
            [
              "--socket",
              socket,
              "--start-session",
              "work",
              "--tmux",
              ENV.fetch("LIBTMUX_TEST_TMUX", "tmux")
            ],
            input: reader,
            out: writer,
            err: errors
          )
        assert_equal 1, status
        assert_match(/MCP could not start session work/, errors.string)
        assert_empty Dir
                       .glob(File.join(directory, "**", "*"), File::FNM_DOTMATCH)
                       .select { |path| File.socket?(path) }
      ensure
        [reader, input, output, writer].each { |io| io.close unless io.closed? }
      end
    end
  end

  private

  def with_protocol_peer(source)
    Dir.mktmpdir("libtmux-ruby-protocol-") do |directory|
      executable = LibTmuxTest::StubExecutable.write(File.join(directory, "mcp-peer"), source)
      Open3.popen2(executable) do |input, output, child|
        yield input, output, child
      ensure
        Example.reap_protocol_child(input, child)
      end
    end
  end

  def send_frame(io, **message)
    io.write(JSON.generate({ jsonrpc: "2.0", **message }) + "\n")
  end

  def frame(
    io,
    stage,
    timeout: (stage == "initialize") ? Example::MCP_STARTUP_TIMEOUT : Example::MCP_RESPONSE_TIMEOUT
  )
    JSON.parse(line(io, "MCP #{stage}", timeout: timeout))
  end

  def line(io, stage, timeout:)
    @frame_readers ||= {}
    reader = @frame_readers[io] ||= Example::FrameReader.new(io)
    reader.read(stage, timeout: timeout)
  rescue RuntimeError => error
    flunk error.message
  end
end
