# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/controlling_terminal"
require_relative "../support/tmux_fixture"
require "libtmux/workspace/cli"
require "stringio"
require "pty"
require "open3"

class WorkspaceCLIIntegrationTest < Minitest::Test
  include LibTmuxTest::ControllingTerminal

  def test_switch_selects_current_client_after_apply_and_retains_creations_on_failure
    LibTmuxTest::TmuxFixture.open do |fixture|
      LibTmux::Server.open(socket_path: fixture.socket_path) do |server|
        token = LibTmux::Internal::Cancellation.new
        PTY.open do |_master, terminal|
          terminal.winsize = [24, 80]
          assert fixture
                   .tmux("set-hook", "-g", "client-attached", "wait-for -S cli-switch-attached")
                   .last
                   .success?
          session = server.list_sessions.first
          worker =
            Thread.new do
              server.attach(session: session.ref, terminal: terminal, term: "xterm", cancel: token)
            rescue LibTmux::Cancelled
              nil
            end
          begin
            assert fixture.tmux("wait-for", "cli-switch-attached").last.success?
            selector = server.list_clients.fetch(0).fetch(:name)
            status, value, diagnostics =
              cli(fixture, ["load", write_config(fixture, "switched"), "--switch", selector])
            assert_equal 0, status
            assert value.fetch("success")
            assert_empty diagnostics
            selected_id = value.fetch("created_refs").fetch("session").fetch("id")
            assert_equal selected_id, server.list_clients.fetch(0).fetch(:session_id)
            assert worker.alive?, "switch must not own or retire the selected client"
            status, value, =
              cli(
                fixture,
                [
                  "load",
                  write_config(fixture, "missing-client"),
                  "--switch",
                  "private-missing-client"
                ]
              )
            assert_equal 3, status
            assert_equal "execution", value.fetch("error").fetch("kind")
            assert_equal 3, value.fetch("result").fetch("created_refs").length
            created_id = value.fetch("result").fetch("created_refs").fetch("session").fetch("id")
            assert_includes server.list_sessions.map(&:id), created_id
            assert_equal selected_id, server.list_clients.fetch(0).fetch(:session_id)
            refute_includes JSON.generate(value), "private-missing-client"
            before = server.list_sessions.map(&:id)
            [["--switch"], ["--switch", ""], ["--attach", "--switch", selector]].each do |flags|
              status, value, =
                cli(fixture, ["load", write_config(fixture, "invalid-switch"), *flags])
              assert_equal 2, status
              refute value.key?("result")
              assert_equal before, server.list_sessions.map(&:id)
            end
          ensure
            token.cancel
            assert worker.join(0.5), "owned terminal fixture client did not retire"
            worker.value
          end
        end
      ensure
        token.close
      end
    end
  end

  def test_live_plan_detached_load_and_conflict_return_distinct_json_results
    LibTmuxTest::TmuxFixture.open do |fixture|
      file = write_config(fixture, "cli")
      valid = File.read(file)
      invalid = JSON.parse(valid).merge("window_options" => { "pane-base-index" => 65_536 })
      File.write(file, JSON.generate(invalid))
      status, value, diagnostics = cli(fixture, ["load", file])
      assert_equal 2, status
      assert_equal "configuration", value.fetch("error").fetch("kind")
      assert_empty diagnostics
      assert_equal 1, fixture.tmux("list-sessions", "-F", '#{session_id}').first.lines.length
      File.write(file, valid)
      status, value, diagnostics = cli(fixture, ["plan", "--live", file])
      assert_equal 0, status
      assert_equal "captured_create", value.fetch("mode")
      assert value.fetch("preconditions").fetch("binding_key")
      assert_empty diagnostics
      assert_equal 1, fixture.tmux("list-sessions", "-F", '#{session_id}').first.lines.length
      status, value, diagnostics = cli(fixture, ["load", file])
      assert_equal 0, status
      assert_equal true, value.fetch("success")
      assert_equal 3, value.fetch("created_refs").length
      assert_empty diagnostics
      assert_empty fixture.tmux("list-clients").first
      status, value, = cli(fixture, ["load", file])
      assert_equal 1, status
      assert_equal "application", value.fetch("error").fetch("kind")
      assert_empty value.fetch("result").fetch("effects")
    end
  end

  def test_directory_availability_is_checked_only_when_loading
    LibTmuxTest::TmuxFixture.open do |fixture|
      file = write_config(fixture, "cli")
      config = JSON.parse(File.read(file))
      File.write(file, JSON.generate(config.merge("start_directory" => "src")))
      directory = File.join(File.dirname(file), "src")

      status, validation, = cli(fixture, ["validate", file], socket: false)
      assert_equal 0, status
      assert validation.fetch("valid")
      status, offline, = cli(fixture, ["plan", file], socket: false)
      assert_equal 0, status
      assert_equal "offline_create", offline.fetch("mode")
      assert_equal directory, offline.fetch("steps").first.fetch("arguments").fetch("cwd")
      status, live, = cli(fixture, ["plan", "--live", file])
      assert_equal 0, status
      assert_equal "captured_create", live.fetch("mode")

      before = fixture.tmux("list-sessions", "-F", '#{session_id}').first
      status, failure, = cli(fixture, ["load", file])
      assert_equal 1, status
      assert_equal "not_sent", failure.fetch("error").fetch("delivery")
      assert_empty failure.fetch("result").fetch("effects")
      assert_equal before, fixture.tmux("list-sessions", "-F", '#{session_id}').first

      Dir.mkdir(directory)
      status, result, = cli(fixture, ["load", file])
      assert_equal 0, status
      assert result.fetch("success")
      pane = result.fetch("created_refs").fetch("pane:0:0").fetch("id")
      cwd, = fixture.tmux("display-message", "-p", "-t", pane, '#{pane_start_path}')
      assert_equal File.realpath(directory), File.realpath(cwd.chomp)

      existing = fixture.tmux("list-sessions", "-F", '#{session_id}').first
      status, conflict, = cli(fixture, ["plan", "--live", file])
      assert_equal 1, status
      assert_equal "execution", conflict.fetch("error").fetch("kind")
      assert_match(/ConflictError/, conflict.fetch("error").fetch("message"))
      assert_equal existing, fixture.tmux("list-sessions", "-F", '#{session_id}').first
    end
  end

  def test_load_and_live_plan_without_a_socket_flag_use_the_server_the_environment_names
    LibTmuxTest::TmuxFixture.open do |fixture|
      # An unnamed socket would land in the fixture's directory, where no server runs.
      environment = {
        "LIBTMUX_SOCKET_PATH" => fixture.socket_path,
        "TMUX_TMPDIR" => File.dirname(fixture.socket_path)
      }
      status, value, diagnostics =
        cli(
          fixture,
          ["plan", "--live", write_config(fixture, "from-variable")],
          socket: false,
          environment: environment
        )
      assert_equal 0, status
      assert_equal "captured_create", value.fetch("mode")
      assert_empty diagnostics
      status, value, diagnostics =
        cli(
          fixture,
          ["load", write_config(fixture, "from-variable")],
          socket: false,
          environment: environment
        )
      assert_equal 0, status
      assert_equal true, value.fetch("success")
      assert_empty diagnostics
      assert_equal %w[fixture from-variable],
                   fixture
                     .tmux("list-sessions", "-F", '#{session_name}')
                     .first
                     .lines
                     .map(&:chomp)
                     .sort
    end
  end

  def test_load_without_a_socket_flag_or_server_fails_without_starting_one
    Dir.mktmpdir("libtmux-ruby-cli-") do |directory|
      file = File.join(directory, "workspace.json")
      File.write(
        file,
        JSON.generate({ session_name: "none", windows: [{ window_name: "one", panes: [{}] }] })
      )
      output, diagnostics = StringIO.new, StringIO.new
      status =
        LibTmux::Workspace::CLI.run(
          ["load", file, "--json"],
          out: output,
          err: diagnostics,
          directory: directory,
          environment: {
            "TMUX_TMPDIR" => directory
          }
        )
      assert_equal 1, status
      assert_equal "execution", JSON.parse(output.string).fetch("error").fetch("kind")
      assert_empty Dir
                     .glob(File.join(directory, "**", "*"), File::FNM_DOTMATCH)
                     .select { |path| File.socket?(path) }
    end
  end

  def test_partial_application_and_interrupt_keep_the_ledger_with_distinct_exit_codes
    LibTmuxTest::TmuxFixture.open do |fixture|
      original = LibTmux::Options.instance_method(:set)
      begin
        LibTmux::Options.define_method(:set) do |*arguments, **options|
          raise LibTmux::TransportError.new("private-payload", delivery: :not_sent)
        end
        status, value, diagnostics = cli(fixture, ["load", write_config(fixture, "partial")])
        assert_equal 3, status
        assert_equal 3, value.fetch("result").fetch("created_refs").length
        refute_includes JSON.generate(value), "private-payload"
        assert_empty diagnostics
      ensure
        LibTmux::Options.define_method(:set, original)
      end
      trace =
        TracePoint.new(:return) do |point|
          next unless point.self.is_a?(LibTmux::Server) && point.method_id == :new_session

          trace.disable
          Thread.current.raise(Interrupt.new("private-interruption"))
        end
      begin
        trace.enable
        status, value, diagnostics = cli(fixture, ["load", write_config(fixture, "interrupted")])
        assert_equal 130, status
        assert_equal "interrupted", value.fetch("error").fetch("kind")
        assert_equal 3, value.fetch("result").fetch("created_refs").length
        refute_includes JSON.generate(value), "private-interruption"
        assert_empty diagnostics
      ensure
        trace.disable
      end
    end
  end

  def test_explicit_attach_owns_only_its_terminal_client_and_returns_after_user_detach
    LibTmuxTest::TmuxFixture.open do |fixture|
      # One PTY write represents key presses, not a paste detected by timing.
      assert fixture.tmux("set-option", "-g", "assume-paste-time", "0").last.success?
      config = write_config(fixture, "attached")
      command = [*workspace_command, "load", "--attach", "--socket", fixture.socket_path, config]
      with_controlling_terminal(command) do |output, input, pid|
        wait_for_terminal_draw(output, "attached")
        assert_equal "attached", fixture.tmux("list-clients", "-F", '#{session_name}').first.chomp
        input.write("\x02d")
        display, status = read_terminal_exit(output, pid)
        assert_equal 0, status, display
        assert_match(/Workspace created/, display)
      end
      assert_empty fixture.tmux("list-clients").first
      assert_equal %w[attached fixture],
                   fixture
                     .tmux("list-sessions", "-F", '#{session_name}')
                     .first
                     .lines
                     .map(&:chomp)
                     .sort
    end
  end

  def test_attach_reuses_exact_session_on_explicit_socket_from_controlling_terminal
    LibTmuxTest::TmuxFixture.open do |fixture|
      LibTmuxTest::TmuxFixture.open do |decoy|
        assert fixture.tmux("set-option", "-g", "assume-paste-time", "0").last.success?
        target, _, status =
          fixture.tmux("new-session", "-d", "-P", "-F", "\#{session_id}", "-s", "wanted", "cat")
        assert status.success?
        target = target.chomp
        before = workspace_layout(fixture)
        decoy_before = workspace_layout(decoy)
        assert_equal 0,
                     attach_and_detach(
                       fixture,
                       target,
                       fixture.executable,
                       "-S",
                       fixture.socket_path,
                       "attach-session",
                       "-t",
                       target
                     )
        assert_equal 0,
                     attach_and_detach(
                       fixture,
                       target,
                       *workspace_command,
                       "attach",
                       "--socket",
                       fixture.socket_path,
                       target,
                       environment: {
                         "LIBTMUX_SOCKET_PATH" => decoy.socket_path
                       }
                     )
        read_only_input = [
          Gem.ruby,
          "-e",
          'STDIN.reopen(IO.popen(["tty"], &:read).chomp, "r"); exec(*ARGV)',
          "--"
        ]
        assert_equal 0,
                     attach_and_detach(
                       fixture,
                       target,
                       *read_only_input,
                       *workspace_command,
                       "attach",
                       "--socket",
                       fixture.socket_path,
                       target
                     )
        assert_terminal_failure(
          [*workspace_command, "attach", "--socket", decoy.socket_path, target],
          /session ID was not found/
        )
        assert_equal before, workspace_layout(fixture)
        assert_equal decoy_before, workspace_layout(decoy)
        assert_empty fixture.tmux("list-clients").first
        assert_empty decoy.tmux("list-clients").first
      end
    end
  end

  def test_attach_rejects_malformed_missing_and_redirected_targets_without_changing_workspace
    LibTmuxTest::TmuxFixture.open do |fixture|
      before = workspace_layout(fixture)
      command = [*workspace_command, "attach", "--socket", fixture.socket_path]
      _, diagnostics, status = Open3.capture3({ "TERM" => "xterm" }, *command, "fixture")
      assert_equal 2, status.exitstatus
      assert_match(/numeric session ID/, diagnostics)
      _, diagnostics, status =
        Open3.capture3({ "TERM" => "xterm" }, *workspace_command, "attach", "$0")
      assert_equal 2, status.exitstatus
      assert_match(/Provide --socket PATH/, diagnostics)
      _, diagnostics, status = Open3.capture3({ "TERM" => "xterm" }, *command, "--live", "$0")
      assert_equal 2, status.exitstatus
      assert_match(/Attach accepts --socket and --timeout/, diagnostics)
      _, diagnostics, status = Open3.capture3({ "TERM" => "xterm" }, *command, "$0")
      assert_equal 1, status.exitstatus
      assert_match(/interactive terminal/, diagnostics)
      redirect = [Gem.ruby, "-e", 'STDOUT.reopen(File::NULL, "w"); exec(*ARGV)', "--"]
      assert_terminal_failure(redirect + command + ["$0"], /interactive terminal/)
      assert_terminal_failure(command + ["$9999"], /session ID was not found/)
      missing_socket = File.join(File.dirname(fixture.socket_path), "missing")
      assert_terminal_failure(
        [*workspace_command, "attach", "--socket", missing_socket, "$0"],
        /Workspace execution failed/
      )
      assert_equal before, workspace_layout(fixture)
      refute File.exist?(missing_socket)
    end
  end

  def test_attach_and_load_refuse_invalid_term_without_changing_workspace
    LibTmuxTest::TmuxFixture.open do |fixture|
      before = workspace_layout(fixture)
      file = write_config(fixture, "uncreated")
      socket = ["--socket", fixture.socket_path]
      load = [*workspace_command, "load", "--attach", "--json", *socket, file]
      with_controlling_terminal(
        load,
        environment: {
          "TERM" => "invalid/type"
        }
      ) do |output, _input, pid|
        diagnostics, status = read_terminal_exit(output, pid)
        assert_equal 2, status, diagnostics
        response = JSON.parse(diagnostics)
        assert_match(/Set TERM to the terminal type/, response.dig("error", "message"))
        refute response.key?("result")
      end

      attach = [*workspace_command, "attach", *socket, "$0"]
      with_controlling_terminal(
        attach,
        environment: {
          "TERM" => "invalid/type"
        }
      ) do |output, _input, pid|
        diagnostics, status = read_terminal_exit(output, pid)
        assert_equal 2, status, diagnostics
        assert_match(/Set TERM to the terminal type/, diagnostics)
      end

      assert_equal before, workspace_layout(fixture)
      assert_empty fixture.tmux("list-clients").first
    end
  end

  private

  def workspace_command
    root = File.expand_path("../..", __dir__)
    load_path = Dir[File.join(root, "gems/*/lib")].join(File::PATH_SEPARATOR)
    [Gem.ruby, "-I", load_path, File.join(root, "gems/libtmux-workspace/exe/libtmux-workspace")]
  end

  def workspace_layout(fixture)
    fixture.tmux(
      "list-panes",
      "-a",
      "-F",
      "\#{session_id} \#{session_name} \#{window_id} \#{pane_id}"
    ).first
  end

  def attach_and_detach(fixture, target, *command, environment: {})
    with_controlling_terminal(command, environment: environment) do |output, input, pid|
      wait_for_terminal_draw(output, "wanted")
      assert_equal target, fixture.tmux("list-clients", "-F", '#{session_id}').first.chomp
      input.write("\x02d")
      read_terminal_exit(output, pid).last
    end
  end

  def assert_terminal_failure(command, expected)
    with_controlling_terminal(command) do |output, _input, pid|
      diagnostics, status = read_terminal_exit(output, pid)
      assert_match expected, diagnostics
      assert_equal 1, status
    end
  end

  def write_config(fixture, name)
    file = File.join(File.dirname(fixture.socket_path), "#{name}.json")
    File.write(
      file,
      JSON.generate({ session_name: name, windows: [{ window_name: "one", panes: [{}] }] })
    )
    file
  end

  def cli(fixture, arguments, socket: true, environment: {})
    output, diagnostics = StringIO.new, StringIO.new
    flags = socket ? ["--socket", fixture.socket_path] : []
    status =
      LibTmux::Workspace::CLI.run(
        [*arguments, "--json", *flags],
        out: output,
        err: diagnostics,
        environment: environment
      )
    [status, JSON.parse(output.string), diagnostics.string]
  end
end
