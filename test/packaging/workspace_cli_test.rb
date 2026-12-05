# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/controlling_terminal"
require_relative "../support/installed_gems"
require_relative "../support/tmux_fixture"
require "json"
require "open3"
require "rubygems/package"
require "tmpdir"

class InstalledWorkspaceCLITest < Minitest::Test
  include LibTmuxTest::ControllingTerminal
  include LibTmuxTest::InstalledGems
  ROOT = File.expand_path("../..", __dir__)

  # Outer: builds and installs the workspace dependency closure, then loads real tmux.
  def test_installed_executable_validates_plans_and_loads_without_repository_imports
    specs = project_specs(ROOT)
    Dir.mktmpdir("libtmux-ruby-installed-workspace-") do |directory|
      home = File.join(directory, "home")
      FileUtils.mkdir_p(File.join(directory, "canonical-home"))
      File.symlink("canonical-home", home)
      FileUtils.mkdir_p(File.join(home, "specifications"))
      local, external = dependency_closure(specs.fetch("libtmux-workspace"), specs)
      external.each { |spec| copy_dependency(spec, home) }
      environment = {
        "GEM_HOME" => home,
        "GEM_PATH" => home,
        "RUBYLIB" => nil,
        "RUBYOPT" => nil,
        "BUNDLE_GEMFILE" => nil,
        "BUNDLE_BIN_PATH" => nil,
        "BUNDLE_LOCKFILE" => nil,
        "BUNDLER_SETUP" => nil,
        "TMUX" => nil,
        "TMUX_PANE" => nil
      }
      local.each do |spec|
        artifact = package_artifact(spec, directory, ROOT)
        output, status =
          Open3.capture2e(
            environment,
            Gem.ruby,
            File.join(RbConfig::CONFIG.fetch("bindir"), "gem"),
            "install",
            "--local",
            "--no-document",
            artifact,
            chdir: directory
          )
        assert status.success?, "artifact installation failed: #{output}"
      end
      executable = File.join(home, "bin", "libtmux-workspace")
      assert File.file?(executable)
      ruby = [Gem.ruby, "-r", write_import_check(directory, specs, local)]
      output, error, status =
        Open3.capture3(environment, *ruby, executable, "--version", chdir: directory)
      assert status.success?, "installed version failed: #{error}"
      assert_equal "#{specs.fetch("libtmux-workspace").version}\n", output
      assert_empty error
      config = File.join(directory, ".tmuxp.json")
      File.write(
        config,
        JSON.generate({ session_name: "installed", windows: [{ window_name: "one", panes: [{}] }] })
      )
      %w[validate plan].each do |command|
        output, error, status =
          Open3.capture3(environment, *ruby, executable, command, "--json", chdir: directory)
        assert status.success?, "installed #{command} failed: #{error}"
        assert_empty error
        value = JSON.parse(output)
        assert_equal(
          command == "validate" ? true : "offline_create",
          command == "validate" ? value.fetch("valid") : value.fetch("mode")
        )
      end
      LibTmuxTest::TmuxFixture.open do |fixture|
        output, error, status =
          Open3.capture3(
            environment,
            *ruby,
            executable,
            "load",
            "--json",
            "--socket",
            fixture.socket_path,
            chdir: directory
          )
        assert status.success?, "installed load failed: #{output} #{error}"
        assert_empty error
        value = JSON.parse(output)
        assert_equal true, value.fetch("success")
        assert_equal 3, value.fetch("created_refs").length
        assert_equal %w[fixture installed],
                     fixture
                       .tmux("list-sessions", "-F", '#{session_name}')
                       .first
                       .lines
                       .map(&:chomp)
                       .sort
        assert_empty fixture.tmux("list-clients").first

        File.write(
          config,
          JSON.generate(
            {
              session_name: "missing-directory",
              windows: [
                {
                  window_name: "one",
                  panes: [{}, { start_directory: "private-missing-directory" }]
                }
              ]
            }
          )
        )
        output, error, status =
          Open3.capture3(
            environment,
            Gem.ruby,
            executable,
            "load",
            "--json",
            "--socket",
            fixture.socket_path,
            chdir: directory
          )
        assert_equal 1, status.exitstatus, error
        assert_empty error
        report = JSON.parse(output)
        assert_equal "application", report.dig("error", "kind")
        assert_equal "not_sent", report.dig("error", "delivery")
        assert_equal "$.windows[0].panes[1]", report.dig("error", "path")
        assert_equal "existing accessible directory", report.dig("error", "expected")
        assert_equal "check_directories", report.dig("result", "failed_action")
        assert_nil report.dig("result", "failed_step")
        assert_empty report.dig("result", "effects")
        refute_includes output, "private-missing-directory"
        assert_equal %w[fixture installed],
                     fixture
                       .tmux("list-sessions", "-F", '#{session_name}')
                       .first
                       .lines
                       .map(&:chomp)
                       .sort

        native_id = value.fetch("created_refs").fetch("session").fetch("id")
        check_installed_attachment(
          fixture,
          config,
          [Gem.ruby, executable],
          environment,
          directory,
          native_id
        )
      end
      source = <<~'RUBY'
        require "libtmux/workspace/cli"
        abort "optional dependency" unless %w[async mcp].all? { |name| Gem::Specification.find_all_by_name(name).empty? }
      RUBY
      output, status = Open3.capture2e(environment, *ruby, "-e", source, chdir: directory)
      assert status.success?, output
      assert_empty output
    end
  end

  private

  def check_installed_attachment(fixture, config, command, environment, directory, native_id)
    assert fixture.tmux("set-option", "-g", "assume-paste-time", "0").last.success?
    marker = "workspace first draw"
    assert fixture.tmux("set-option", "-g", "status-left", marker).last.success?
    assert fixture.tmux("set-option", "-g", "status-left-length", "30").last.success?
    socket = fixture.socket_path
    native = [fixture.executable, "-S", socket, "attach-session", "-t", native_id]
    with_controlling_terminal(native) do |output, input, pid|
      wait_for_terminal_draw(output, marker)
      assert_equal native_id, fixture.tmux("list-clients", "-F", '#{session_id}').first.chomp
      input.write("\x02d")
      assert_equal 0, read_terminal_exit(output, pid).last
    end

    File.write(
      config,
      JSON.generate(
        { session_name: "installed-attach", windows: [{ window_name: "one", panes: [{}] }] }
      )
    )
    load = [*command, "load", "--attach", "--json", "--socket", socket]
    id =
      with_controlling_terminal(
        load,
        environment: environment,
        chdir: directory
      ) do |output, input, pid|
        wait_for_terminal_draw(output, marker)
        drawn_id = fixture.tmux("list-clients", "-F", '#{session_id}').first.chomp
        assert_equal "installed-attach",
                     fixture.tmux("list-clients", "-F", '#{session_name}').first.chomp
        input.write("\x02d")
        display, status = read_terminal_exit(output, pid)
        assert_equal 0, status, display
        ledger = JSON.parse(display.lines.last)
        assert_equal true, ledger.fetch("success")
        assert_equal drawn_id, ledger.fetch("created_refs").fetch("session").fetch("id")
        drawn_id
      end

    attach = [*command, "attach", "--socket", socket, id]
    with_controlling_terminal(
      attach,
      environment: environment,
      chdir: directory
    ) do |output, input, pid|
      wait_for_terminal_draw(output, marker)
      assert_equal id, fixture.tmux("list-clients", "-F", '#{session_id}').first.chomp
      input.write("\x02d")
      assert_equal 0, read_terminal_exit(output, pid).last
    end
    assert_equal %w[fixture installed installed-attach],
                 fixture
                   .tmux("list-sessions", "-F", '#{session_name}')
                   .first
                   .lines
                   .map(&:chomp)
                   .sort
    assert_empty fixture.tmux("list-clients").first
  end
end
