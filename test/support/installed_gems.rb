# frozen_string_literal: true

require "fileutils"
require "json"
require "libtmux/tmux_version"
require "open3"
require "tmpdir"

load File.expand_path("../../scripts/examples/examples", __dir__) unless defined?(ExampleManifest)

module LibTmuxTest
  module InstalledGems
    private

    def project_specs(root)
      Dir[File.join(root, "gems", "*", "*.gemspec")].to_h do |manifest|
        spec = Gem::Specification.load(manifest)
        [spec.name, spec]
      end
    end

    # Recognize every project feature. Only this consumer's installed gems may supply it.
    def write_import_check(directory, specs, local)
      suffixes = []
      allowed = []
      specs.each_value do |spec|
        spec
          .lib_files
          .grep(/\.rb\z/)
          .each do |file|
            root = spec.require_paths.find { |path| file.start_with?(path + "/") }
            next unless root

            suffixes << file.delete_prefix(root)
            allowed << File.join("gems", spec.full_name, file) if local.include?(spec)
          end
      end
      guard = File.join(directory, "check_installed_imports.rb")
      File.write(guard, <<~RUBY)
        at_exit do
          home = File.realpath(ENV.fetch("GEM_HOME"))
          suffixes = #{suffixes.uniq.inspect}
          installed = #{allowed.inspect}.to_h { |file| [File.join(home, file), true] }
          own = $LOADED_FEATURES.select { |path| path.end_with?(*suffixes) }
          leaked = own.find { |path| !installed.key?(File.realpath(path)) }
          if own.empty? || leaked
            warn(leaked ? "repository import: " + leaked : "no libtmux features loaded")
            exit 2
          end
        end
      RUBY
      guard
    end

    def package_artifact(spec, directory, root)
      if ENV["LIBTMUX_RELEASE_DIR"]
        require "json"
        release = File.expand_path(ENV.fetch("LIBTMUX_RELEASE_DIR"), root)
        unless release == File.join(root, "pkg/release")
          raise "release artifacts must be in pkg/release"
        end

        unless @release_manifest
          load File.join(root, "scripts/release/release.rb") unless defined?(GemRelease)
          identity = JSON.parse(File.read(File.join(release, "release.json")))
          @release_manifest =
            GemRelease.new(root).verify(
              tag: identity.fetch("tag"),
              commit: identity.fetch("commit")
            )
        end
        artifact =
          @release_manifest.fetch("artifacts").find { |entry| entry.fetch("name") == spec.name }
        unless artifact.fetch("version") == spec.version.to_s
          raise "release version differs from checkout"
        end

        return File.join(release, artifact.fetch("filename"))
      end

      artifact = File.join(directory, "#{spec.full_name}.gem")
      Dir.chdir(File.join(root, "gems", spec.name)) do
        Gem::Package.build(spec, false, true, artifact)
      end
      artifact
    end

    def run_installed_examples(package, environment, directory, root, *ruby_options)
      manifest = ExampleManifest.new(root)
      destination = File.join(directory, "examples")
      FileUtils.cp_r(File.join(root, "examples"), destination) unless File.directory?(destination)
      release = nil
      manifest
        .data
        .fetch("programs")
        .select { |entry| entry.fetch("gem") == package }
        .each do |entry|
          declared = entry.dig("api", "capabilities").to_a
          if !declared.empty? || entry.dig("api", "minimum_tmux")
            release ||= ExampleManifest.executable_release("tmux", environment)
          end
          unavailable =
            declared
              .map { |id| LibTmux::Internal::Capabilities.capability(id) }
              .reject { |capability| capability.available?(release) }
          if unavailable.empty? && (minimum = manifest.unmet_example_minimum(entry, release))
            warn "Omitted installed example #{entry.fetch("id")} on tmux #{release.text}. It requires tmux #{minimum} or newer."
            next
          end
          output, status =
            Open3.capture2e(
              environment.merge("LIBTMUX_EXAMPLE_INSTALLED" => "1"),
              Gem.ruby,
              *ruby_options,
              "-W:no-experimental",
              File.join(directory, entry.fetch("path")),
              chdir: directory
            )
          unless unavailable.empty?
            # The program must reach the library's typed refusal.
            assert_equal 1,
                         status.exitstatus,
                         "expected feature refusal in #{entry.fetch("id")}: #{output}"
            assert_match(/LibTmux::UnsupportedFeatureError: /, output)
            next
          end
          assert status.success?, "installed example #{entry.fetch("id")} failed: #{output}"
          expected = entry["output"] || entry.dig("api", "output") || "PASS #{entry.fetch("id")}\n"
          assert_equal expected.b, output.b
        end
    end

    def run_installed_recipe_blocks(package, environment, *ruby_options)
      root = File.expand_path("../..", __dir__)
      manifest = ExampleManifest.new(root).data
      sources =
        manifest.fetch("snippets").to_h { |entry| [entry.fetch("id"), entry.fetch("source")] }
      programs = manifest.fetch("programs").to_h { |entry| [entry.fetch("path"), entry] }
      blocks =
        File.read(File.join(root, "docs/recipes.md"), encoding: "UTF-8").scan(
          %r{^<!-- example: (\S+) -->\n```ruby\n(.*?)^```\n<!-- /example -->}m
        )
      refute_empty blocks
      blocks.each do |id, source|
        entry = programs.fetch(sources.fetch(id))
        next unless entry.fetch("gem") == package

        Dir.mktmpdir("libtmux-ruby-recipe-") do |directory|
          file = File.join(directory, "recipe.rb")
          File.binwrite(file, source)
          output, status =
            Open3.capture2e(
              environment,
              Gem.ruby,
              *ruby_options,
              "-W:no-experimental",
              file,
              chdir: directory
            )
          assert status.success?, "copied recipe #{id} failed: #{output}"
          expected = entry["output"] || entry.dig("api", "output")
          assert_equal expected.b, output.b, id if expected
        end
      end
    end

    def run_installed_type_consumer(package, environment, directory, guard)
      # Runtime imports and recipes run before checker-only dependencies enter
      # this gem home, so they cannot hide an undeclared runtime dependency.
      _local, dependencies = dependency_closure(Gem::Specification.find_by_name("rbs"), {})
      dependencies.each { |spec| copy_dependency(spec, environment.fetch("GEM_HOME")) }
      consumer = File.join(directory, "type_consumer.rb")
      unless File.file?(consumer)
        FileUtils.cp(File.expand_path("../types/consumer.rb", __dir__), consumer)
      end
      output, status =
        Open3.capture2e(
          environment,
          Gem.ruby,
          "-r",
          guard,
          "-W:no-experimental",
          consumer,
          package,
          chdir: directory
        )
      assert status.success?, "installed signature consumer #{package} failed: #{output}"
      report = JSON.parse(output)
      assert_equal package, report.fetch("package")
      refute_empty report.fetch("exercised")
      assert_equal false, report.fetch("whole_program_static_check")
      puts "Signature consumer #{package}: #{report.fetch("exercised").join(", ")}"
    end

    def dependency_closure(root, local_specs)
      ordered = []
      visited = {}
      visit =
        lambda do |spec|
          return if visited[spec.name]

          visited[spec.name] = true
          spec.runtime_dependencies.each do |dependency|
            child =
              local_specs[dependency.name] ||
                Gem::Specification.find_by_name(dependency.name, dependency.requirement)
            assert dependency.matches_spec?(child), "unsatisfied #{dependency} for #{spec.name}"
            visit.call(child)
          end
          ordered << spec
        end
      visit.call(root)
      ordered.partition { |spec| local_specs.key?(spec.name) }
    end

    def copy_dependency(spec, home)
      return if spec.default_gem?

      FileUtils.mkdir_p(File.join(home, "gems"))
      FileUtils.cp_r(spec.full_gem_path, File.join(home, "gems", spec.full_name))
      FileUtils.cp(spec.loaded_from, File.join(home, "specifications", "#{spec.full_name}.gemspec"))
      return unless File.directory?(spec.extension_dir)

      target = File.join(home, spec.extension_dir.delete_prefix("#{spec.base_dir}/"))
      FileUtils.mkdir_p(File.dirname(target))
      FileUtils.cp_r(spec.extension_dir, target)
    end
  end
end
