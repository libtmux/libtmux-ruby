# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/readme_blocks"
require_relative "../support/stub_executable"
require "fileutils"
require "json"
require "libtmux/mcp"
require "open3"
require "shellwords"
require "tmpdir"

load File.expand_path("../../scripts/examples/examples", __dir__) unless defined?(ExampleManifest)

# Runs the commands, client configurations and workspace files the READMEs
# print, as written, against tmux servers that live in a private directory.
# Commands that install software or set up the checkout are accounted for
# below; any other command without a verifier fails the test.
class ReadmeCommandsTest < Minitest::Test
  Blocks = LibTmuxTest::ReadmeBlocks
  DEADLINE = 30
  CATALOG = LibTmux::MCP.const_get(:Catalog)

  # What a README says a command shows or does, beyond exiting successfully.
  CLAIMS = { /list-windows -t work\z/ => /editor/ }.freeze

  class Sandbox
    attr_reader :directory, :work

    # A directory named like the sandbox's own, so that releasing it may remove it.
    def initialize(executable: nil)
      @tmux = executable
      @directory = Dir.mktmpdir("#{LibTmuxTest::Sandbox::PREFIX}readme-", "/tmp")
      @work = File.join(directory, "work")
      @variables = {}
      home = File.join(directory, "home")
      bin = File.join(directory, "bin")
      [work, home, bin, File.join(directory, "t")].each { |path| FileUtils.mkdir_p(path) }
      File.symlink(tmux, File.join(bin, "tmux"))
      %w[libtmux-mcp libtmux-workspace].each do |name|
        LibTmuxTest::StubExecutable.write(
          File.join(bin, name),
          'exec RUBY, "-W:no-experimental", EXECUTABLE, *ARGV',
          RUBY: Gem.ruby,
          EXECUTABLE: Gem.bin_path(name, name)
        )
      end
      @env =
        LibTmuxTest::Sandbox.scrub(ENV).merge(
          "HOME" => home,
          "TMPDIR" => directory,
          "TMUX_TMPDIR" => File.join(directory, "t"),
          "PATH" => "#{bin}#{File::PATH_SEPARATOR}#{ENV.fetch("PATH")}",
          "XDG_CONFIG_HOME" => File.join(home, ".config")
        )
    end

    def tmux
      @tmux ||=
        begin
          name = ENV.fetch("LIBTMUX_TEST_TMUX", "tmux")
          candidates =
            (
              if name.include?(File::SEPARATOR)
                [name]
              else
                ENV.fetch("PATH").split(File::PATH_SEPARATOR).map { |dir| File.join(dir, name) }
              end
            )
          candidates.find { |path| File.file?(path) && File.executable?(path) } or
            raise "tmux executable is unavailable"
        end
    end

    def tmux_release
      @tmux_release ||= ExampleManifest.executable_release(tmux, @env)
    end

    Result = Struct.new(:stdout, :stderr, :status)

    def run(*command, input: "")
      Open3.popen3(
        @env.merge(@variables),
        *command,
        chdir: work,
        pgroup: true
      ) do |stdin, stdout, stderr, thread|
        stdin.write(input)
        stdin.close
        readers = [stdout, stderr].map { |io| Thread.new { io.read } }
        unless thread.join(DEADLINE)
          Process.kill("KILL", -thread.pid)
          thread.join
          raise "#{command.join(" ")} did not finish in #{DEADLINE} seconds"
        end
        Result.new(readers[0].value, readers[1].value, thread.value)
      end
    end

    def shell(command)
      run("/bin/sh", "-c", command)
    end

    def variable(name)
      @variables[name]
    end

    # A page that says "set TMUX_SOCKET to an existing tmux socket" gets one.
    # Asked again, it stops the earlier server and starts a new one, so each
    # command that creates a session finds none of its own name.
    def provide_socket
      run(tmux, "-S", @variables["TMUX_SOCKET"], "kill-server") if @variables["TMUX_SOCKET"]
      @sockets = @sockets.to_i + 1
      socket = File.join(directory, "env#{@sockets}.sock")
      created = run(tmux, "-S", socket, "-f", "/dev/null", "new-session", "-d", "-s", "existing")
      unless created.status.success?
        raise "could not start the TMUX_SOCKET server: #{created.stderr}"
      end

      @variables["TMUX_SOCKET"] = socket
    end

    # `NAME=$(...)` keeps its value for the commands after it, as in a shell.
    def assign(command)
      name = command[/\A[A-Z][A-Z0-9_]*/]
      result = shell("#{command}; printf %s \"$#{name}\"")
      @variables[name] = result.stdout if result.status.success?
      result
    end

    # The server binds an enrollment socket under TMPDIR, whose path must stay
    # under the Unix socket limit; CI sets TMPDIR to /tmp for the same reason.
    def mcp(argv, where)
      executable = Gem.bin_path("libtmux-mcp", "libtmux-mcp")
      Open3.popen3(
        @env.merge(@variables, "TMPDIR" => "/tmp"),
        Gem.ruby,
        "-W:no-experimental",
        executable,
        *argv,
        chdir: work
      ) do |stdin, stdout, stderr, thread|
        session = McpSession.new(stdin, stdout, stderr, "#{where}: libtmux-mcp #{argv.join(" ")}")
        session.request(
          "initialize",
          protocolVersion: "2025-11-25",
          capabilities: {
          },
          clientInfo: {
            name: "readme",
            version: "1"
          }
        )
        session.notify("notifications/initialized")
        yield session
        stdin.close
        finished = thread.join(DEADLINE)
        Process.kill("KILL", thread.pid) unless finished
        Result.new(stdout.read, stderr.read, finished ? thread.value : nil)
      end
    end

    # The commands start servers on purpose, so only one that still answers
    # after kill-server fails the test, and its directory stays. A test that
    # is already failing keeps its own failure: the tests call this from
    # ensure, where raising would replace it, so the leftover is only said.
    def close
      released = LibTmuxTest::Sandbox.release(directory, tmux: tmux)
      return if released.answering.empty?

      message =
        "a server still answers at #{released.answering.join(", ")}, so #{File.basename(directory)} was kept"
      raise Minitest::Assertion, message unless $!

      warn message
    end
  end

  class McpSession
    def initialize(input, output, error, label)
      @input, @output, @error, @label, @id = input, output, error, label, 0
    end

    def notify(method)
      @input.write(JSON.generate({ jsonrpc: "2.0", method: method }) + "\n")
    end

    def request(method, **params)
      @id += 1
      @input.write(
        JSON.generate({ jsonrpc: "2.0", id: @id, method: method, params: params }) + "\n"
      )
      loop do
        unless IO.select([@output], nil, nil, DEADLINE)
          raise Minitest::Assertion, "#{@label}: no response to #{method}"
        end

        line = @output.gets or
          raise Minitest::Assertion, "#{@label}: output closed during #{method}: #{@error.read}"
        message = JSON.parse(line)
        return message.fetch("result") if message["id"] == @id
      end
    end

    def tools
      request("tools/list").fetch("tools").map { |tool| tool.fetch("name") }
    end

    def capabilities
      request("tools/call", name: "tmux_capabilities", arguments: {}).fetch(
        "structuredContent"
      ).fetch("data")
    end
  end

  Blocks::DOCUMENTS.each do |path|
    define_method("test_commands_in_#{path.tr("/.-", "___")}_run_as_written") do
      run_markdown(Blocks.read(path), path)
    end
  end

  def test_mcp_tool_table_states_the_defaults_the_server_serves
    markdown = Blocks.read("gems/libtmux-mcp/README.md")
    table = tool_table(markdown)
    assert_equal CATALOG::NAMES.sort, table.keys.sort
    assert_equal CATALOG::READ_ONLY.sort, table.select { |_, enabled| enabled }.keys.sort
    sandbox = Sandbox.new
    begin
      assert sandbox
               .run(
                 sandbox.tmux,
                 "-L",
                 "agent",
                 "-f",
                 "/dev/null",
                 "new-session",
                 "-d",
                 "-s",
                 "work"
               )
               .status
               .success?
      everything =
        table.reject { |_, enabled| enabled }.keys.flat_map { |name| ["--enable-tool", name] }
      sandbox.mcp(["--socket-name", "agent", *everything], "tool table") do |session|
        assert_equal table.keys.sort, session.tools.sort
      end
    ensure
      sandbox.close
    end
  end

  def test_the_runner_keeps_its_directory_and_fails_when_kill_server_leaves_a_server
    with_a_server_kill_server_leaves do |sandbox|
      error = assert_raises(Minitest::Assertion) { sandbox.close }
      assert_includes error.message, "a server still answers at t/tmux-#{Process.uid}/agent"
      assert_includes error.message, "#{File.basename(sandbox.directory)} was kept"
      assert File.directory?(sandbox.directory),
             "removed the directory of a server that was not stopped"
    end
  end

  def test_a_server_the_runner_cannot_stop_does_not_replace_the_failure_that_ended_the_test
    with_a_server_kill_server_leaves do |sandbox|
      error =
        assert_raises(RuntimeError) do
          raise "the failure the test ended with"
        ensure
          _, warned = capture_io { sandbox.close }
          assert_includes warned, "#{File.basename(sandbox.directory)} was kept"
        end
      assert_equal "the failure the test ended with", error.message
      assert File.directory?(sandbox.directory),
             "removed the directory of a server that was not stopped"
    end
  end

  def test_the_runner_hands_its_commands_no_variable_that_names_a_server
    decoys = {
      "TMUX" => "/decoy/server,1,0",
      "TMUX_PANE" => "%9",
      "LIBTMUX_SOCKET" => "decoy",
      "LIBTMUX_SOCKET_PATH" => "/decoy/path",
      "LIBTMUX_SOCKET_NAME" => "decoy"
    }
    saved = decoys.keys.to_h { |name| [name, ENV.fetch(name, nil)] }
    sandbox = nil
    begin
      decoys.each { |name, value| ENV[name] = value }
      sandbox = Sandbox.new
      names =
        sandbox
          .shell("env | sed -n -E 's/^(TMUX|TMUX_PANE|LIBTMUX_SOCKET[A-Z_]*)=.*/\\1/p'")
          .stdout
          .lines
          .map(&:chomp)
      own =
        sandbox.shell(
          "test \"$TMUX_TMPDIR\" = #{Shellwords.escape(File.join(sandbox.directory, "t"))}"
        )
    ensure
      saved.each { |name, value| ENV[name] = value }
      sandbox&.close
    end
    assert_empty names
    assert_predicate own.status, :success?, "the runner's TMUX_TMPDIR is not its own directory"
  end

  def test_the_runner_rejects_what_the_readmes_must_not_do
    broken = "```console\n$ tmux -L control no-such-command\n```\n"
    assert_match(/no-such-command/, refusal(broken))

    assert_match(/no verifier/, refusal("```console\n$ curl https://example.invalid\n```\n"))
    assert_match(/no verifier/, refusal("```console\n$ ruby no-such-example.rb\n```\n"))

    workspace = "```yaml\nsession_name: a\nwindows:\n  - window_name: a\n    panes: [{}]\n```\n"
    validate = "```console\n$ libtmux-workspace validate workspace.yaml\n```\n"
    assert_match(
      /output differs/,
      refusal(workspace + validate + "```text\nWorkspace configuration is invalid.\n```\n")
    )

    invalid = "```yaml\nsession_name: a\nwindows: []\n```\n"
    assert_match(/validate workspace\.yaml/, refusal(invalid + validate))

    start = "```console\n$ tmux -L control new-session -d\n```\n"
    wrong_default = "| [`tmux_capture`](#{Blocks::TOOL_PAGES}/tmux_capture/) | Enabled | x |\n"
    assert_match(
      /tool table differs/,
      refusal(wrong_default + start + "```console\n$ libtmux-mcp --socket-name control\n```\n")
    )

    assert_match(
      /Invalid arguments/,
      refusal(start + "```console\n$ libtmux-mcp --socket-name control --no-such-option\n```\n")
    )

    assert_match(/does not show a command/, refusal("Prose only.\n"))
  end

  def test_split_recipe_does_not_require_a_posix_login_shell
    sandbox = Sandbox.new
    recipe = File.join(Blocks::ROOT, "examples/api/split_resize.rb")
    result = sandbox.run("env", "SHELL=/bin/cat", "LC_ALL=C", Gem.ruby, recipe)
    assert result.status.success?, result.stderr
    assert_equal "captured: café\nside pane: 20 columns\n".b, result.stdout.b
  ensure
    sandbox&.close
  end

  def test_each_workspace_load_runs_against_a_server_of_its_own
    workspace = "```yaml\nsession_name: a\nwindows:\n  - window_name: a\n    panes: [{}]\n```\n"
    load =
      "```console\n$ libtmux-workspace load \\\n    --socket \"$TMUX_SOCKET\" \\\n    workspace.yaml\n```\n"
    run_markdown(workspace + load + load, "control.md")
  end

  def test_the_runner_omits_one_example_and_checks_the_following_command
    previous_tmux = ENV["LIBTMUX_TEST_TMUX"]
    Dir.mktmpdir("libtmux-ruby-readme-floor-") do |directory|
      commands = File.join(directory, "commands")
      ENV["LIBTMUX_TEST_TMUX"] = LibTmuxTest::StubExecutable.write(
        File.join(directory, "tmux"),
        <<~'STUB',
        File.open(COMMANDS, "a") { |file| file.puts(ARGV.join(" ")) }
        case ARGV
        when ["-V"] then puts "tmux 3.4"
        when ["list-windows", "-t", "work"] then puts "editor"
        else abort "unexpected tmux command: #{ARGV.inspect}"
        end
      STUB
        COMMANDS: commands
      )
      markdown = <<~MARKDOWN
        ```console
        $ ruby capture.rb
        ```

        ```console
        $ tmux list-windows -t work
        ```
        ```text
        editor
        ```
      MARKDOWN
      _, warnings = capture_io { run_markdown(markdown, "README.md") }
      assert_match(/api_capture.*requires tmux 3\.6/, warnings)
      assert_includes File.readlines(commands, chomp: true), "list-windows -t work"
    end
  ensure
    ENV["LIBTMUX_TEST_TMUX"] = previous_tmux
  end

  private

  # A runner whose tmux ignores kill-server, with one server it cannot stop.
  def with_a_server_kill_server_leaves
    real = Sandbox.new
    Dir.mktmpdir("libtmux-ruby-readme-noop-") do |bin|
      noop = LibTmuxTest::StubExecutable.write(File.join(bin, "tmux"), <<~'STUB', TMUX: real.tmux)
        exit if ARGV.include?("kill-server")
        exec TMUX, *ARGV
      STUB
      sandbox = Sandbox.new(executable: noop)
      begin
        assert sandbox
                 .run(
                   sandbox.tmux,
                   "-L",
                   "agent",
                   "-f",
                   "/dev/null",
                   "new-session",
                   "-d",
                   "-s",
                   "work"
                 )
                 .status
                 .success?
        yield sandbox
      ensure
        LibTmuxTest::Sandbox.release(sandbox.directory, tmux: real.tmux)
        real.close
      end
    end
  end

  def refusal(markdown)
    assert_raises(Minitest::Assertion) { run_markdown(markdown, "control.md") }.message
  end

  def run_markdown(markdown, where)
    sandbox = Sandbox.new
    yaml = Blocks.fences(markdown).find { |fence| fence.language == "yaml" }
    File.write(File.join(sandbox.work, "workspace.yaml"), yaml.lines.join("\n") + "\n") if yaml
    table = tool_table(markdown)
    sandbox.provide_socket if markdown.include?("$TMUX_SOCKET")
    events =
      Blocks.steps(markdown).map { |step| [step.line, step] } +
        Blocks
          .fences(markdown)
          .select { |fence| fence.language == "json" }
          .map { |fence| [fence.line, fence] }
    ran = false
    events
      .sort_by(&:first)
      .each do |line, event|
        ran = true
        if event.is_a?(Blocks::Fence)
          configuration = JSON.parse(event.lines.join("\n")).fetch("mcpServers")
          configuration.each_value do |server|
            assert_equal "libtmux-mcp",
                         server.fetch("command"),
                         "#{where}:#{line}: not a libtmux-mcp client entry"
            launch(sandbox, server.fetch("args"), table, "#{where}:#{line}")
          end
        else
          step(sandbox, event, table, "#{where}:#{line}")
        end
      end
    assert ran, "#{where} does not show a command or client configuration to run"
  ensure
    sandbox&.close
  end

  def step(sandbox, step, table, where)
    command = step.command
    words = Blocks.words(command)
    if command.match?(/\A[A-Z][A-Z0-9_]*=/)
      assert sandbox.assign(command).status.success?, "#{where}: #{command}"
    elsif words.first == "gem"
      nil # Names and flags are checked by test/unit/readme_blocks_test.rb; installing needs the network.
    elsif words.first(5) == %w[mise exec -- bundle exec] && words[5] == "ruby" &&
          words[6]&.start_with?("examples/")
      run_ruby_example(sandbox, File.join(Blocks::ROOT, words[6]), step, where)
    elsif words.first == "ruby" && words.length == 2 && (source = ruby_example(words[1]))
      # The page says to save the example above under that name; the example source is that program.
      run_ruby_example(sandbox, source, step, where)
    elsif words.first == "mise"
      nil # Checkout setup and builds; test/packaging builds and installs the artifacts.
    elsif %w[claude codex].include?(words.first) && words[1, 2] == %w[mcp add] &&
          words.include?("--")
      server = words.drop(words.index("--") + 1)
      assert_equal "libtmux-mcp", server.first, "#{where}: not a libtmux-mcp client command"
      launch(sandbox, server.drop(1), table, where)
    elsif words.first == "libtmux-mcp"
      launch(sandbox, words.drop(1), table, where)
    elsif %w[tmux libtmux-workspace rm].include?(words.first)
      if words.first == "libtmux-workspace" && words.include?("load") &&
           sandbox.variable("TMUX_SOCKET")
        sandbox.provide_socket
      end
      result = sandbox.shell(command)
      assert result.status.success?, "#{where}: #{command}\n#{result.stdout}#{result.stderr}"
      if step.output
        assert_equal step.output, result.stdout, "#{where}: output differs from the page"
      end
      inspect_output(command, words, result, where)
    else
      flunk "#{where}: no verifier for the command #{command}"
    end
  end

  def run_ruby_example(sandbox, source, step, where)
    manifest = @example_manifest ||= ExampleManifest.new(Blocks::ROOT)
    path = source.delete_prefix(Blocks::ROOT + File::SEPARATOR)
    entry = manifest.data.fetch("programs").find { |program| program.fetch("path") == path }
    if entry&.dig("api", "minimum_tmux")
      release = sandbox.tmux_release
      if (minimum = manifest.unmet_example_minimum(entry, release))
        warn "Omitted Ruby example #{entry.fetch("id")} in #{where} on tmux #{release.text}. It requires tmux #{minimum} or newer."
        return
      end
    end
    result = sandbox.run(Gem.ruby, "-W:no-experimental", source)
    assert result.status.success?, "#{where}: #{step.command}\n#{result.stderr}"
    assert_equal step.output, result.stdout, "#{where}: output differs from the page" if step.output
  end

  def ruby_example(name)
    %w[examples examples/api]
      .map { |dir| File.join(Blocks::ROOT, dir, name) }
      .find { |path| File.file?(path) }
  end

  def inspect_output(command, words, result, where)
    if words.first == "libtmux-workspace" && words.last == "--version"
      expected =
        Gem::Specification
          .load(File.join(Blocks::ROOT, "gems/libtmux-workspace/libtmux-workspace.gemspec"))
          .version
          .to_s
      assert_equal "#{expected}\n", result.stdout, "#{where}: version differs from the gem"
    end
    if words.include?("--json")
      value = JSON.parse(result.stdout)
      refute value.key?("error"), "#{where}: #{result.stdout}"
      assert value.fetch("success"), "#{where}: #{result.stdout}" if words[1] == "load"
    end
    CLAIMS.each do |pattern, shown|
      assert_match shown, result.stdout, "#{where}: #{command}" if command.match?(pattern)
    end
  end

  # Runs `libtmux-mcp ARGS` against the server the page started, over stdio.
  def launch(sandbox, argv, table, where)
    socket = sandbox.variable("TMUX_SOCKET")
    argv = argv.map { |word| word.gsub("$TMUX_SOCKET", socket.to_s) }
    options = argv.each_cons(2).to_h { |flag, value| [flag, value] }
    enabled =
      CATALOG::READ_ONLY +
        argv.each_cons(2).filter_map { |flag, value| value if flag == "--enable-tool" }
    endpoint = options.fetch("--endpoint", "local")
    setup =
      argv
        .each_cons(2)
        .filter_map { |flag, value| value.split("=", 2).last if flag == "--enroll-pane" }
    setup = setup.map { |name| File.expand_path(name, sandbox.work) }
    served = nil
    flag =
      options.key?("--socket-name") ? ["-L", options["--socket-name"]] : ["-S", options["--socket"]]
    # --start-session starts a server only when none answers, and then stops it at EOF unless --keep.
    answering = sandbox.run(sandbox.tmux, *flag, "has-session").status.success?
    result =
      sandbox.mcp(argv, where) do |session|
        served = session.tools.sort
        assert_equal endpoint,
                     session.capabilities.fetch("endpoint"),
                     "#{where}: --endpoint is not the public alias"
        setup.each do |file|
          assert_equal 0o600, File.stat(file).mode & 0o777, "#{where}: setup file is not private"
          assert File.read(file).start_with?("source "),
                 "#{where}: setup file does not source the helper"
        end
      end
    assert_equal enabled.uniq.sort, served, "#{where}: tools served differ from the tools enabled"
    unless table.empty? || argv.include?("--enable-tool")
      assert_equal table.select { |_, on| on }.keys.sort,
                   served,
                   "#{where}: the tool table differs from the default tools"
    end
    assert_equal 0,
                 result.status&.exitstatus,
                 "#{where}: EOF did not end the server: #{result.stderr}"
    assert_empty result.stderr, "#{where}: the server wrote to stderr"
    setup.each { |file| refute File.exist?(file), "#{where}: setup file survived EOF" }
    stops = options.key?("--start-session") && !answering && !argv.include?("--keep")
    remains = sandbox.run(sandbox.tmux, *flag, "has-session").status.success?
    if stops
      refute remains, "#{where}: EOF left the server --start-session started"
    else
      assert remains, "#{where}: EOF stopped a daemon the server did not start"
    end
  end

  # Tool name => enabled by default, from the rows of the Tools | Default table.
  def tool_table(markdown)
    markdown
      .lines
      .grep(/\A\| .*\[`tmux_[a-z_]+`\].* \| (?:Enabled|Disabled) \|/)
      .each_with_object({}) do |row, table|
        state = row[/\| (Enabled|Disabled) \|/, 1] == "Enabled"
        row.split(" | ").first.scan(/\[`(tmux_[a-z_]+)`\]/) { |(name)| table[name] = state }
      end
  end
end
