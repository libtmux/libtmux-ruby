# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/installed_gems"
require_relative "../support/stub_executable"
require "fileutils"
require "json"
require "open3"
require "rubygems/package"
require "tmpdir"

class PackageTest < Minitest::Test
  include LibTmuxTest::InstalledGems
  ROOT = File.expand_path("../..", __dir__)
  IMPORTS = {
    "libtmux" => "libtmux",
    "libtmux-async" => "libtmux/async",
    "libtmux-mcp" => "libtmux/mcp",
    "libtmux-workspace" => "libtmux/workspace"
  }.freeze

  def test_runtime_dependencies_accept_minor_updates_and_preserve_sibling_versions
    floors = {
      "json" => "3.0.2",
      "psych" => "5.5.0",
      "mcp" => "1.5.1",
      "async" => "2.46.0",
      "digest" => "3.2.1"
    }
    IMPORTS.each_key do |name|
      spec = Gem::Specification.load(File.join(ROOT, "gems", name, "#{name}.gemspec"))
      spec.runtime_dependencies.each do |dependency|
        if (floor = floors[dependency.name])
          major, minor = Gem::Version.new(floor).segments
          assert dependency.match?(dependency.name, floor), dependency.to_s
          assert dependency.match?(dependency.name, "#{major}.#{minor + 1}.0"), dependency.to_s
          refute dependency.match?(dependency.name, "#{major + 1}.0.0"), dependency.to_s
        elsif IMPORTS.key?(dependency.name)
          assert_equal Gem::Requirement.new("= #{spec.version}"), dependency.requirement
        end
      end
    end
  end

  # Outer: builds and installs artifacts into isolated gem homes.
  def test_installed_imports_use_declared_dependencies_without_starting_resources
    specs = project_specs(ROOT)
    assert_equal IMPORTS.keys.sort, specs.keys.sort

    Dir.mktmpdir("libtmux-ruby-packaging-") do |temporary|
      # A contributor can keep the installed examples in a directory named libtmux.
      directory = File.join(temporary, "libtmux")
      Dir.mkdir(directory)
      artifacts =
        specs.to_h do |name, spec|
          assert_equal "MIT", spec.license
          assert_includes spec.files, "LICENSE"
          assert spec.files.any? { |file| file.start_with?("sig/") }, "missing signatures: #{name}"
          refute spec.files.any? { |file| file.start_with?("test/", "vendor/", "benchmark/") }
          artifact = package_artifact(spec, directory, ROOT)
          [name, artifact]
        end

      IMPORTS.each do |name, import|
        home = File.join(directory, name)
        FileUtils.mkdir_p(File.join(directory, "#{name}-canonical"))
        File.symlink("#{name}-canonical", home)
        FileUtils.mkdir_p(File.join(home, "specifications"))
        local, external = dependency_closure(specs.fetch(name), specs)
        external.each { |spec| copy_dependency(spec, home) }
        environment = {
          "GEM_HOME" => home,
          "GEM_PATH" => home,
          "RUBYLIB" => nil,
          "LC_ALL" => "C",
          "RUBYOPT" => nil,
          "BUNDLE_GEMFILE" => nil,
          "BUNDLE_BIN_PATH" => nil,
          "BUNDLE_LOCKFILE" => nil,
          "BUNDLER_SETUP" => nil,
          "TMUX" => nil,
          "TMUX_PANE" => nil
        }
        local.each do |spec|
          command = [
            Gem.ruby,
            File.join(RbConfig::CONFIG.fetch("bindir"), "gem"),
            "install",
            "--local",
            "--no-document",
            artifacts.fetch(spec.name)
          ]
          output, status = Open3.capture2e(environment, *command, chdir: directory)
          assert status.success?, "#{name} installation failed: #{output}"
        end
        source = <<~'RUBY'
          before_threads = Thread.list
          before_scheduler = Fiber.scheduler
          trace = TracePoint.new(:call, :c_call) do |event|
            if [:spawn, :exec, :fork, :system, :`].include?(event.method_id)
              raise "import attempted process creation: #{event.method_id}"
            end
            if event.self == Thread && [:new, :start].include?(event.method_id)
              raise "import attempted thread creation"
            end
            if event.self == Fiber && event.method_id == :set_scheduler
              raise "import attempted scheduler activation"
            end
          end
          trace.enable { require ARGV.fetch(0) }
          raise "import started a thread" unless Thread.list == before_threads
          raise "import changed scheduler" unless Fiber.scheduler == before_scheduler
          raise "missing version" unless LibTmux::VERSION.is_a?(String)
          if ["libtmux", "libtmux/workspace"].include?(ARGV.fetch(0))
            raise "optional dependency installed" unless Gem::Specification.find_all_by_name("async").empty? && Gem::Specification.find_all_by_name("mcp").empty?
          end
        RUBY
        guard = write_import_check(directory, specs, local)
        output, status =
          Open3.capture2e(
            environment,
            Gem.ruby,
            "-r",
            guard,
            "-e",
            source,
            import,
            chdir: directory
          )
        assert status.success?, "#{name} import failed: #{output}"
        assert_empty output, "#{name} import wrote output"
        if name == "libtmux"
          output, status =
            Open3.capture2e(
              environment,
              Gem.ruby,
              "-r",
              guard,
              "-I",
              File.join(ROOT, "gems/libtmux/lib"),
              "-rlibtmux",
              "-e",
              "",
              chdir: directory
            )
          assert_equal 2, status.exitstatus
          assert_includes output, "repository import: #{ROOT}/gems/libtmux/lib/"
          workspace = File.join(ROOT, "gems/libtmux-workspace/lib")
          output, status =
            Open3.capture2e(
              environment,
              Gem.ruby,
              "-r",
              guard,
              "-I",
              workspace,
              "-rlibtmux",
              "-rlibtmux/workspace/version",
              "-e",
              "",
              chdir: directory
            )
          assert_equal 2, status.exitstatus, output
          assert_includes output, "repository import: #{workspace}/libtmux/workspace/version.rb"
        end
        run_installed_shell_helper(environment, directory) if name == "libtmux-mcp"
        run_installed_examples(name, environment, directory, ROOT, "-r", guard)
        run_installed_recipe_blocks(name, environment, "-r", guard)
        run_installed_job_recipe(environment, directory, "-r", guard) if name == "libtmux"
        run_installed_type_consumer(name, environment, directory, guard)
      end
    end
  end

  def test_installed_example_minimum_does_not_skip_api_refusal_or_other_programs
    Dir.mktmpdir("libtmux-ruby-package-floor-") do |root|
      examples = File.join(root, "examples")
      destination = File.join(root, "run")
      FileUtils.mkdir_p([examples, destination])
      programs =
        [
          ["future", { "minimum_tmux" => "3.6" }, 'raise "the ineligible example ran"'],
          ["control", { "capabilities" => ["control-mode"] }, <<~'RUBY'],
          require "libtmux/errors"
          File.write("control-ran", "")
          begin
            raise LibTmux::UnsupportedFeatureError, "control requires tmux 3.7"
          rescue LibTmux::UnsupportedFeatureError => error
            abort "#{error.class}: #{error.message}"
          end
        RUBY
          ["ready", {}, 'File.write("ready-ran", ""); puts "ready"']
        ].map do |id, requirements, source|
          File.write(File.join(examples, "#{id}.rb"), source)
          {
            "id" => id,
            "path" => "examples/#{id}.rb",
            "gem" => "libtmux",
            "api" => {
              "output" => "ready\n",
              **requirements
            }
          }
        end
      File.write(
        File.join(examples, "manifest.json"),
        JSON.generate("version" => 2, "programs" => programs)
      )
      LibTmuxTest::StubExecutable.write(File.join(root, "tmux"), 'puts "tmux 3.4"')
      environment = { "PATH" => "#{root}#{File::PATH_SEPARATOR}#{ENV.fetch("PATH")}" }
      _, warnings = capture_io { run_installed_examples("libtmux", environment, destination, root) }
      assert_match(/future.*requires tmux 3\.6/, warnings)
      assert File.file?(File.join(destination, "control-ran")), "must still run the API refusal"
      assert File.file?(File.join(destination, "ready-ran")), "must still run the following example"
    end
  end

  def test_installed_job_recipe_requires_tmux_3_6
    Dir.mktmpdir("libtmux-ruby-job-floor-") do |directory|
      tmux = LibTmuxTest::StubExecutable.write(File.join(directory, "tmux"), <<~'STUB')
        abort "expected a version query" unless ARGV == ["-V"]
        puts "tmux 3.4"
      STUB
      _, warnings =
        capture_io { run_installed_job_recipe({ "LIBTMUX_TEST_TMUX" => tmux }, directory) }
      assert_match(/job_resume on tmux 3\.4.*requires tmux 3\.6/, warnings)
      assert_equal ["tmux"], Dir.children(directory)
    end
  end

  private

  def run_installed_job_recipe(environment, directory, *ruby_options)
    executable = environment.fetch("LIBTMUX_TEST_TMUX") { ENV.fetch("LIBTMUX_TEST_TMUX", "tmux") }
    release = ExampleManifest.executable_release(executable, environment)
    minimum = "3.6"
    if release < ExampleManifest.releases.parse(minimum)
      warn "Omitted installed recipe job_resume on tmux #{release.text}. It requires tmux #{minimum} or newer."
      return
    end

    recipe = File.join(directory, "examples", "job_resume.rb")
    input = File.join(directory, "mixed inventory.tsv")
    state = File.join(directory, "inventory state")
    checkpoint = File.join(state, "checkpoint.json")
    normalized = File.join(state, "normalized.json")
    summary = File.join(state, "summary.json")
    File.write(input, "Apple\t2\napple\t1\nPear\t4\n")

    Dir.mktmpdir("libtmux-ruby-recipe-", "/tmp") do |runtime|
      invoke =
        lambda do |*options, **settings|
          result =
            Open3.capture3(
              environment.merge("TMPDIR" => runtime, **settings),
              Gem.ruby,
              *ruby_options,
              recipe,
              input,
              state,
              *options,
              chdir: directory
            )
          assert_empty Dir.children(runtime), "recipe left an owned daemon directory"
          result
        end
      output, error, status = invoke.call("--fail-summarize")
      assert_equal 23, status.exitstatus, output + error
      assert_includes output, "normalize completed"
      assert_includes error, "summarize exited with status 23"
      assert_includes error.b, "injected failure in summarize (résumé)".b
      assert File.file?(normalized)
      refute File.exist?(summary)
      assert_equal ["normalize"],
                   JSON.parse(File.read(checkpoint, encoding: "UTF-8")).fetch("stages").keys

      output, error, status = invoke.call
      assert status.success?, error
      assert_includes output, "normalize cached"
      assert_includes output, "summarize completed"
      assert_equal({ "Apple" => 3, "Pear" => 4 }, JSON.parse(File.read(summary, encoding: "UTF-8")))

      output, error, status =
        invoke.call("LIBTMUX_TEST_TMUX" => File.join(directory, "never-start-tmux"))
      assert status.success?, error
      assert_includes output, "normalize cached"
      assert_includes output, "summarize cached"

      File.write(input, "Apple\t8\nPêra\t1\n")
      output, error, status = invoke.call
      assert status.success?, error
      assert_includes output, "normalize completed"
      assert_includes output, "summarize completed"
      assert_equal({ "Apple" => 8, "Pêra" => 1 }, JSON.parse(File.read(summary, encoding: "UTF-8")))

      File.write(normalized, "corrupt artifact")
      output, error, status = invoke.call
      assert status.success?, error
      assert_includes output, "normalize completed"
      assert_equal [["Apple", 8], ["Pêra", 1]], JSON.parse(File.read(normalized, encoding: "UTF-8"))

      File.write(checkpoint, "corrupt checkpoint")
      output, error, status = invoke.call
      assert status.success?, error
      assert_includes output, "normalize completed"
      assert_includes output, "summarize completed"
      assert_equal({ "Apple" => 8, "Pêra" => 1 }, JSON.parse(File.read(summary, encoding: "UTF-8")))
    end
  end

  def run_installed_shell_helper(environment, directory)
    source = <<~'RUBY'
      require 'libtmux/mcp'
      require 'libtmux/mcp/enrollment'
      path = File.join(Dir.pwd, 'helper.sock')
      listener = UNIXServer.new(path)
      invitation = LibTmux::MCP.const_get(:EnrollmentRegistry)::Invitation.new(reference: nil, capture: nil, listener: listener, path: path)
      _integration, _path, token, ruby, helper, load_path = invitation.shell_arguments
      installed_home = File.realpath(ENV.fetch('GEM_HOME')) + File::SEPARATOR
      raise 'helper is outside installed gem' unless File.realpath(helper).start_with?(installed_home)
      poison = File.join(Dir.pwd, 'untrusted-ruby')
      Dir.mkdir(poison)
      Dir.mkdir(File.join(poison, 'libtmux'))
      %w[socket.rb digest.rb libtmux/process.rb poison.rb].each do |name|
        File.write(File.join(poison, name), "raise 'ambient Ruby dependency was loaded'\n")
      end
      script = "printf '%s\\n' \"$PWD\" \"$TMUX\" \"$TMUX_PANE\"; printf '\\000\\377' >&2; exit 9"
      digest = Digest::SHA256.hexdigest(script)
      run_id = 'a' * 32
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.5
      command = ['/usr/bin/env', 'TMUX=literal $value;#', 'TMUX_PANE=%23', "RUBYOPT=-r#{poison}/poison", "RUBYLIB=#{poison}",
        "GEM_HOME=#{poison}", "GEM_PATH=#{poison}", ruby, '--disable=rubyopt,gems', '-I', load_path, helper, [path].pack('m0'), token, deadline.to_s, run_id, digest, 'ready']
      worker = Thread.new { LibTmux::Internal::ProcessExecutor.new.run(command, timeout: 0.5) }
      begin
        raise 'installed helper did not connect' unless IO.select([listener], nil, nil, 0.5)
        peer = listener.accept
        read_line = lambda do
          line = +''.b
          until line.end_with?("\n")
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            raise 'installed helper response deadline' unless remaining.positive? && IO.select([peer], nil, nil, remaining)
            line << peer.readpartial(1)
          end
          line.chomp
        end
        raise 'helper identity frame' unless read_line.call == "READY #{run_id} #{token} #{digest} #{Process.pid}"
        peer.write("GRANT #{run_id} #{token} #{digest}\n")
        raise 'helper grant frame' unless read_line.call == "AUTHORIZED #{run_id} #{token} #{digest}"
        peer.write("SCRIPT #{run_id} #{token} #{digest} #{script.bytesize} 4096 4096\n#{script}")
        expected = "#{Dir.pwd}\nliteral $value;#\n%23\n".b
        raise 'helper native status' unless read_line.call == "RESULT #{run_id} #{token} #{digest} EXIT 9 #{expected.bytesize} 2"
        raise 'helper output bytes' unless peer.read(expected.bytesize + 2) == expected + "\x00\xff".b
      ensure
        peer&.close
        listener.close
        File.unlink(path)
        raise 'helper owner did not settle' unless worker.join(0.5)
      end
      raise 'helper failed' unless worker.value.success?
    RUBY
    output, status =
      Open3.capture2e(environment, Gem.ruby, "-W:no-experimental", "-e", source, chdir: directory)
    assert status.success?, "installed authored helper closure failed: #{output}"
    assert_empty output, "installed authored helper wrote protocol data outside its socket"
  end
end
