# frozen_string_literal: true

require_relative "../test_helper"
require "yaml"

load File.expand_path("../../scripts/ci-plan/ci-plan", __dir__) unless defined?(CIPlan)
load File.expand_path("../../scripts/release/release-ci", __dir__) unless defined?(ReleaseCI)

# The workflow takes its jobs from the plan and lists no version, the release
# stays bound to a full run, and a matrix entry that builds a tmux release but
# runs no version-check test would pass its job, so the workflow must fail on
# one. Each rule has a mutation that has to be reported.
class CompatibilityWorkflowTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  WORKFLOW =
    YAML.safe_load_file(File.join(ROOT, ".github/workflows/compatibility.yml"), aliases: false)
  RELEASE = YAML.safe_load_file(File.join(ROOT, ".github/workflows/release.yml"), aliases: false)
  MANIFEST = CIManifest.load

  MATRIX_OUTPUTS = {
    "cell" => "cells",
    "unsupported" => "unsupported",
    "development" => "development"
  }.freeze
  FLAGS = {
    "release_artifacts" => "release_artifacts",
    "cell" => "run_cells",
    "unsupported" => "run_unsupported",
    "development" => "run_development"
  }.freeze

  def self.copy(object)
    Marshal.load(Marshal.dump(object))
  end

  def self.triggers(workflow)
    workflow.fetch("on") { workflow.fetch(true) }
  end

  def self.strings(object, skip = %w[description])
    case object
    when Hash
      object.flat_map { |key, value| skip.include?(key) ? [] : strings(value, skip) }
    when Array
      object.flat_map { |value| strings(value, skip) }
    when String
      [object]
    else
      []
    end
  end

  def self.needs(job)
    Array(job["needs"])
  end

  def self.steps_of(job)
    job.fetch("steps", [])
  end

  # The matrix fields a job reads that its plan output does not carry.
  def self.field_problems(workflow)
    result = CIPlan.plan(MANIFEST, event: "workflow_dispatch", scope: "full")
    MATRIX_OUTPUTS.flat_map do |job, output|
      emitted = result.fetch(output).flat_map(&:keys).uniq
      read =
        strings(workflow.fetch("jobs").fetch(job))
          .flat_map { |text| text.scan(/matrix\.(\w+)/).flatten }
          .uniq
      (read - emitted).map { |field| "#{job}: reads matrix.#{field}, which the plan does not emit" }
    end
  end

  def self.problems(workflow, release)
    found = field_problems(workflow)
    jobs = workflow.fetch("jobs")
    names =
      CIManifest.supported(MANIFEST) + CIManifest.unsupported(MANIFEST) +
        MANIFEST.fetch("development").map { |entry| entry.fetch("tmux") }
    strings(workflow).each do |text|
      names.each do |name|
        if text.match?(/(?<![\w.])#{Regexp.escape(name)}(?![\w.])/)
          found << "the workflow names tmux #{name}, which only the manifest may"
        end
      end
    end
    unless (%w[plan report] + FLAGS.keys - jobs.keys).empty?
      return *found, "the workflow needs a plan, the conditional jobs and the report"
    end

    MATRIX_OUTPUTS.each do |job, output|
      unless jobs.fetch(job).dig("strategy", "matrix") ==
               "${{ fromJSON(needs.plan.outputs.#{output}) }}"
        found << "#{job}: the matrix must come from the plan"
      end
      unless jobs.fetch(job).fetch("runs-on") == "${{ needs.plan.outputs.os }}"
        found << "#{job}: must run on the image the plan chose"
      end
    end
    FLAGS.each do |job, flag|
      found << "#{job}: must wait for the plan" unless needs(jobs.fetch(job)) == ["plan"]
      unless jobs.fetch(job)["if"] == "needs.plan.outputs.#{flag} == 'true'"
        found << "#{job}: runs when the plan says so and no other way"
      end
    end
    jobs.each do |name, job|
      if job.dig("strategy", "matrix").is_a?(Hash)
        found << "#{name}: the matrix is listed in the workflow"
      end
    end

    report = jobs.fetch("report")
    unless report["name"] == "All required cells"
      found << "report: keeps its name, All required cells"
    end
    unless report["if"].to_s.delete(" ") == "${{always()}}"
      found << "report: must run when a job it waits for failed"
    end
    unless needs(report).sort == (jobs.keys - ["report"]).sort
      found << "report: must wait for every other job"
    end
    verify =
      steps_of(report).find { |step| step["run"].to_s.include?("scripts/ci-plan/ci-plan verify") }
    unless verify && verify.dig("env", "NEEDS") == "${{ toJSON(needs) }}"
      found << "report: must verify the needs context with the plan script"
    end
    merge =
      steps_of(report).find { |step| step["run"].to_s.include?("scripts/matrix/matrix --merge") }
    unless merge && merge["run"].include?("--require-all") &&
             merge["run"].include?('--only "$CELLS"') &&
             merge.dig("env", "CELLS") == "${{ needs.plan.outputs.ids }}"
      found << "report: must require the planned cells"
    end

    group = workflow.fetch("concurrency")
    # A dispatch and a call carry a scope, and a push and a pull request do not.
    unless group["group"].include?("inputs.scope && github.run_id ||")
      found << "a dispatched or called run must have its own concurrency group"
    end
    unless group["group"].include?(
             "github.event_name == 'pull_request' && github.ref || github.sha"
           )
      found << "a push and a pull request must keep their groups"
    end
    unless group["cancel-in-progress"] == "${{ github.event_name == 'pull_request' }}"
      found << "only a pull request may cancel the run it supersedes"
    end

    inputs = triggers(workflow).dig("workflow_dispatch", "inputs")
    unless inputs.keys.sort == %w[os ruby scope tmate tmux-ref]
      found << "the dispatch inputs are not the plan's"
    end
    unless inputs.dig("scope", "options") == CIPlan::SCOPES &&
             inputs.dig("scope", "default") == "edges"
      found << "the scope input must offer exactly the plan's scopes and default to edges"
    end
    unless inputs.dig("os", "options") == CIPlan::RUNNERS
      found << "the os input must offer exactly the plan's runner images"
    end
    unless triggers(workflow).dig("workflow_call", "inputs", "scope", "required") == true
      found << "the workflow_call scope input must be required"
    end
    plan_env = steps_of(jobs.fetch("plan")).filter_map { |step| step["env"] }.reduce({}, :merge)
    inputs.each_key do |name|
      unless plan_env.values.include?("${{ inputs.#{name} }}")
        found << "plan: the #{name} input must reach the plan"
      end
    end
    jobs.each do |name, job|
      steps_of(job).each do |step|
        if step["run"].to_s.include?("inputs.")
          found << "#{name}: an input may reach a script only through env"
        end
      end
    end
    if strings(workflow).any? { |text| text.match?(/macos/i) }
      found << "the workflow must not run on macOS"
    end

    call =
      release.fetch("jobs").values.find { |job| job["uses"].to_s.end_with?("/compatibility.yml") }
    found << "release: a job must call compatibility.yml" unless call
    unless call && call.dig("with", "scope") == "full"
      found << "release: the call must ask for scope full"
    end
    name = release.fetch("jobs").key(call)
    chain = release.fetch("jobs").transform_values { |job| needs(job) }
    reaches = ->(job) do
      chain.fetch(job).include?(name) ||
        chain.fetch(job).any? { |parent| chain.key?(parent) && reaches.call(parent) }
    end
    (release.fetch("jobs").keys - [name]).each do |job|
      found << "release: #{job} must wait for the full compatibility run" unless reaches.call(job)
    end
    found
  end

  BUILD_ACTION = "libtmux/setup-tmux"
  BUILDING_JOBS = %w[cell unsupported development].freeze

  # The shared action downloads, checks, builds and caches every tmux. A run
  # script that configures or makes tmux, or a use of the action that is not
  # pinned to a full commit, brings back a second recipe.
  def self.build_problems(workflow)
    found = []
    jobs = workflow.fetch("jobs")
    jobs.each do |name, job|
      steps_of(job).each do |step|
        if step["run"].to_s.match?(%r{\./configure|\bmake\b|autogen\.sh})
          found << "#{name}: builds tmux in a run script; use #{BUILD_ACTION}"
        end
        uses = step["uses"].to_s
        if uses.start_with?("#{BUILD_ACTION}@") && !uses.match?(/@[0-9a-f]{40}\z/)
          found << "#{name}: #{BUILD_ACTION} must be pinned to a full commit SHA"
        end
      end
    end
    BUILDING_JOBS.each do |name|
      unless steps_of(jobs.fetch(name)).any? { |step|
               step["uses"].to_s.start_with?("#{BUILD_ACTION}@")
             }
        found << "#{name}: must build tmux with #{BUILD_ACTION}"
      end
    end
    found
  end

  BUILD_MUTATIONS = {
    "a job builds tmux by hand again" => [
      ->(w, _r) do
        w["jobs"]["cell"]["steps"] << { "run" => "./configure --prefix=/tmp/tmux && make install" }
      end,
      "cell: builds tmux in a run script"
    ],
    "a job runs autogen itself" => [
      ->(w, _r) { w["jobs"]["development"]["steps"] << { "run" => "sh autogen.sh" } },
      "development: builds tmux in a run script"
    ],
    "a job stops using the action" => [
      ->(w, _r) do
        w["jobs"]["unsupported"]["steps"].reject! { |s| s["uses"].to_s.start_with?(BUILD_ACTION) }
      end,
      "unsupported: must build tmux with"
    ],
    "the action is pinned to a branch" => [
      ->(w, _r) do
        w["jobs"]["cell"]["steps"].each do |s|
          s["uses"] = "#{BUILD_ACTION}@main" if s["uses"].to_s.start_with?(BUILD_ACTION)
        end
      end,
      "must be pinned to a full commit SHA"
    ]
  }.freeze

  def test_every_tmux_build_comes_from_the_shared_action
    assert_equal [], self.class.build_problems(WORKFLOW)
  end

  def test_a_build_mutation_is_reported
    BUILD_MUTATIONS.each do |description, (mutation, message)|
      workflow, = mutate(&mutation)
      problems = self.class.build_problems(workflow)
      assert problems.any? { |problem| problem.include?(message) },
             "#{description}: #{message} not in #{problems.inspect}"
    end
  end

  TMATE = "mxschmitt/action-tmate"
  TEST_JOBS = %w[cell unsupported development].freeze

  # What makes a debugging session unsafe or misplaced.
  def self.session_problems(workflow, release)
    found = []
    jobs = workflow.fetch("jobs")
    jobs.each do |name, job|
      sessions = steps_of(job).select { |step| step["uses"].to_s.start_with?(TMATE) }
      if !sessions.empty? && !TEST_JOBS.include?(name)
        found << "#{name}: a debugging session belongs only in the test jobs"
      end
      next unless TEST_JOBS.include?(name)

      unless sessions.length == 2
        found << "#{name}: must offer a session before the tests and one after a failure"
      end
      sessions.each do |step|
        unless step["uses"].match?(/\A#{TMATE}@[0-9a-f]{40}\z/)
          found << "a debugging session must be pinned to a full commit SHA"
        end
        unless step.dig("with", "limit-access-to-actor") == true
          found << "a debugging session must be limited to the actor"
        end
        unless step["timeout-minutes"].is_a?(Integer)
          found << "a debugging session needs its own time limit"
        end
        unless step["if"].to_s.include?("github.event_name == 'workflow_dispatch'") &&
                 step["if"].to_s.include?("matrix.tmate ==")
          found << "a debugging session runs only on a dispatch, on the job the plan chose"
        end
      end
      unless job["timeout-minutes"].to_s.match?(
               /\A\$\{\{ matrix\.tmate == 'off' && \d+ \|\| \d+ \}\}\z/
             )
        found << "#{name}: the job must cap its time and give the debugging job more"
      end
    end
    inputs = triggers(workflow).dig("workflow_dispatch", "inputs")
    unless inputs.dig("tmate", "options") == CIPlan::TMATE_MODES &&
             inputs.dig("tmate", "default") == "off"
      found << "the tmate input must offer exactly the plan's modes and default to off"
    end
    plan_env = steps_of(jobs.fetch("plan")).filter_map { |step| step["env"] }.reduce({}, :merge)
    unless plan_env["TMATE"] == "${{ inputs.tmate }}"
      found << "plan: must pass the tmate input through env"
    end
    if strings(release).any? { |text| text.include?(TMATE) }
      found << "release: a release never opens a debugging session"
    end
    found
  end

  def reported(workflow, release, message)
    problems = self.class.problems(workflow, release)
    assert problems.any? { |problem| problem.include?(message) }, [message, problems].inspect
  end

  def mutate(&block)
    workflow = self.class.copy(WORKFLOW)
    release = self.class.copy(RELEASE)
    block.call(workflow, release)
    [workflow, release]
  end

  def test_the_workflows_follow_the_plan
    assert_equal [], self.class.problems(WORKFLOW, RELEASE)
  end

  MUTATIONS = {
    "a tmux version returns to the workflow" => [
      ->(w, _r) { w["jobs"]["cell"]["env"]["PINNED"] = "3.6" },
      "names tmux 3.6"
    ],
    "the development commit returns to the workflow" => [
      ->(w, _r) { w["jobs"]["development"]["env"]["REF"] = "next-3.9" },
      "names tmux next-3.9"
    ],
    "a job reads a field the plan does not emit" => [
      ->(w, _r) { w["jobs"]["cell"]["env"]["RUNNER"] = "${{ matrix.platform.runner }}" },
      "cell: reads matrix.platform"
    ],
    "a matrix is listed again" => [
      ->(w, _r) { w["jobs"]["cell"]["strategy"]["matrix"] = { "ruby" => ["4.0.7"] } },
      "the matrix must come from the plan"
    ],
    "a matrix reads another output" => [
      ->(w, _r) do
        w["jobs"]["unsupported"]["strategy"]["matrix"] = "${{ fromJSON(needs.plan.outputs.cells) }}"
      end,
      "unsupported: the matrix must come from the plan"
    ],
    "a job runs on a fixed image" => [
      ->(w, _r) { w["jobs"]["cell"]["runs-on"] = "ubuntu-24.04" },
      "must run on the image the plan chose"
    ],
    "a job stops waiting for the plan" => [
      ->(w, _r) { w["jobs"]["development"].delete("needs") },
      "development: must wait for the plan"
    ],
    "a job runs on an event instead of the plan" => [
      ->(w, _r) do
        w["jobs"]["release_artifacts"]["if"] = "github.event_name != 'workflow_dispatch'"
      end,
      "release_artifacts: runs when the plan says so"
    ],
    "a job runs when another flag says so" => [
      ->(w, _r) { w["jobs"]["unsupported"]["if"] = "needs.plan.outputs.run_cells == 'true'" },
      "unsupported: runs when the plan says so"
    ],
    "the report is renamed" => [
      ->(w, _r) { w["jobs"]["report"]["name"] = "Report" },
      "keeps its name"
    ],
    "the report is skipped after a failure" => [
      ->(w, _r) { w["jobs"]["report"].delete("if") },
      "must run when a job it waits for failed"
    ],
    "the report forgets a job" => [
      ->(w, _r) { w["jobs"]["report"]["needs"] -= ["development"] },
      "must wait for every other job"
    ],
    "a job is added that the report does not wait for" => [
      ->(w, _r) { w["jobs"]["extra"] = { "runs-on" => "ubuntu-24.04", "steps" => [] } },
      "must wait for every other job"
    ],
    "the report stops verifying the plan" => [
      ->(w, _r) do
        w["jobs"]["report"]["steps"].reject! { |s| s["run"].to_s.include?("ci-plan verify") }
      end,
      "must verify the needs context"
    ],
    "the report requires every cell again" => [
      ->(w, _r) do
        w["jobs"]["report"]["steps"].find { |s| s["run"].to_s.include?("matrix --merge") }[
          "run"
        ].sub!(' --only "$CELLS"', "")
      end,
      "must require the planned cells"
    ],
    "a dispatch shares its group with the push" => [
      ->(w, _r) do
        w["concurrency"]["group"] = w["concurrency"]["group"].sub(
          "inputs.scope && github.run_id || ",
          ""
        )
      end,
      "must have its own concurrency group"
    ],
    "a pull request shares one group with every other" => [
      ->(w, _r) do
        w["concurrency"]["group"] = w["concurrency"]["group"].sub(
          "github.event_name == 'pull_request' && github.ref || ",
          ""
        )
      end,
      "must keep their groups"
    ],
    "every run cancels its predecessor" => [
      ->(w, _r) { w["concurrency"]["cancel-in-progress"] = true },
      "only a pull request may cancel"
    ],
    "an input is dropped from the dispatch" => [
      ->(w, _r) do
        CompatibilityWorkflowTest.triggers(w)["workflow_dispatch"]["inputs"].delete("ruby")
      end,
      "the dispatch inputs are not the plan's"
    ],
    "the scope input defaults to full" => [
      ->(w, _r) do
        CompatibilityWorkflowTest.triggers(w)["workflow_dispatch"]["inputs"]["scope"][
          "default"
        ] = "full"
      end,
      "default to edges"
    ],
    "the scope input offers another scope" => [
      ->(w, _r) do
        CompatibilityWorkflowTest.triggers(w)["workflow_dispatch"]["inputs"]["scope"][
          "options"
        ] = %w[edges full]
      end,
      "the plan's scopes"
    ],
    "the os input offers macOS" => [
      ->(w, _r) do
        CompatibilityWorkflowTest.triggers(w)["workflow_dispatch"]["inputs"]["os"][
          "options"
        ] << "macos-15"
      end,
      "the plan's runner images"
    ],
    "the workflow_call scope is optional" => [
      ->(w, _r) do
        CompatibilityWorkflowTest.triggers(w)["workflow_call"]["inputs"]["scope"][
          "required"
        ] = false
      end,
      "scope input must be required"
    ],
    "an input stops reaching the plan" => [
      ->(w, _r) { w["jobs"]["plan"]["steps"].each { |s| s["env"]&.delete("RUBY") } },
      "plan: the ruby input must reach the plan"
    ],
    "an input is used inline in a script" => [
      ->(w, _r) do
        w["jobs"]["plan"]["steps"].last[
          "run"
        ] = 'ruby scripts/ci-plan/ci-plan plan --ruby "${{ inputs.ruby }}"'
      end,
      "only through env"
    ],
    "a macOS runner is added" => [
      ->(w, _r) { w["jobs"]["extra"] = { "runs-on" => "macos-15" } },
      "must not run on macOS"
    ],
    "the release stops calling compatibility" => [
      ->(_w, r) { r["jobs"]["compatibility"]["uses"] = "./.github/workflows/docs.yml" },
      "a job must call compatibility.yml"
    ],
    "the release asks for the edges" => [
      ->(_w, r) { r["jobs"]["compatibility"]["with"]["scope"] = "edges" },
      "must ask for scope full"
    ],
    "the release prepares without waiting" => [
      ->(_w, r) { r["jobs"]["prepare"].delete("needs") },
      "prepare must wait for the full compatibility run"
    ],
    "the upload skips the preparation" => [
      ->(_w, r) { r["jobs"]["publish"]["needs"] = [] },
      "publish must wait for the full compatibility run"
    ]
  }.freeze

  SESSION_MUTATIONS = {
    "the session is not pinned to a commit" => [
      ->(w, _r) do
        w["jobs"]["cell"]["steps"].each do |s|
          s["uses"] = "#{TMATE}@v3" if s["uses"].to_s.start_with?(TMATE)
        end
      end,
      "pinned to a full commit SHA"
    ],
    "the session is open to every collaborator" => [
      ->(w, _r) do
        w["jobs"]["cell"]["steps"].each do |s|
          s["with"]["limit-access-to-actor"] = false if s["uses"].to_s.start_with?(TMATE)
        end
      end,
      "limited to the actor"
    ],
    "the session has no time limit of its own" => [
      ->(w, _r) do
        w["jobs"]["development"]["steps"].each do |s|
          s.delete("timeout-minutes") if s["uses"].to_s.start_with?(TMATE)
        end
      end,
      "its own time limit"
    ],
    "the session runs on every event" => [
      ->(w, _r) do
        w["jobs"]["unsupported"]["steps"].each do |s|
          s["if"] = "${{ matrix.tmate == 'before-tests' }}" if s["uses"].to_s.start_with?(TMATE)
        end
      end,
      "only on a dispatch"
    ],
    "the session runs on every job" => [
      ->(w, _r) do
        w["jobs"]["cell"]["steps"].each do |s|
          s["if"] = "${{ github.event_name == 'workflow_dispatch' }}" if s["uses"].to_s.start_with?(
            TMATE
          )
        end
      end,
      "on the job the plan chose"
    ],
    "the session moves to the report" => [
      ->(w, _r) { w["jobs"]["report"]["steps"] << { "uses" => "#{TMATE}@#{"a" * 40}" } },
      "report: a debugging session belongs only in the test jobs"
    ],
    "a test job drops one session" => [
      ->(w, _r) do
        w["jobs"]["cell"]["steps"].reject! do |s|
          s["name"] == "Open a tmate session after a failure"
        end
      end,
      "cell: must offer a session before the tests"
    ],
    "a test job's time ignores the session" => [
      ->(w, _r) { w["jobs"]["unsupported"]["timeout-minutes"] = 10 },
      "give the debugging job more"
    ],
    "the tmate input offers another mode" => [
      ->(w, _r) do
        CompatibilityWorkflowTest.triggers(w)["workflow_dispatch"]["inputs"]["tmate"][
          "options"
        ] = %w[off always]
      end,
      "the plan's modes"
    ],
    "the tmate input defaults to a session" => [
      ->(w, _r) do
        CompatibilityWorkflowTest.triggers(w)["workflow_dispatch"]["inputs"]["tmate"][
          "default"
        ] = "before-tests"
      end,
      "default to off"
    ],
    "the plan stops hearing the tmate input" => [
      ->(w, _r) { w["jobs"]["plan"]["steps"].each { |s| s["env"]&.delete("TMATE") } },
      "must pass the tmate input"
    ],
    "a session returns to the release" => [
      ->(_w, r) { r["jobs"]["publish"]["steps"] << { "uses" => "#{TMATE}@#{"a" * 40}" } },
      "a release never opens a debugging session"
    ]
  }.freeze

  def test_the_debugging_session_is_safe
    assert_equal [], self.class.session_problems(WORKFLOW, RELEASE)
  end

  def test_no_other_workflow_opens_a_session
    Dir[File.join(ROOT, ".github/workflows/*.yml")].each do |path|
      next if File.basename(path) == "compatibility.yml"

      refute_includes File.read(path), TMATE, path
    end
  end

  def test_a_session_mutation_is_reported
    SESSION_MUTATIONS.each do |description, (mutation, message)|
      workflow, release = mutate(&mutation)
      problems = self.class.session_problems(workflow, release)
      assert problems.any? { |problem| problem.include?(message) },
             "#{description}: #{message} not in #{problems.inspect}"
    end
  end

  def test_a_mutation_is_reported
    MUTATIONS.each do |description, (mutation, message)|
      workflow, release = mutate(&mutation)
      problems = self.class.problems(workflow, release)
      assert problems.any? { |problem| problem.include?(message) },
             "#{description}: #{message} not in #{problems.inspect}"
    end
  end

  def test_the_unsupported_job_selects_its_test_through_the_version_check_script
    job = WORKFLOW.fetch("jobs").fetch("unsupported")
    runs = job.fetch("steps").map { |step| step["run"] }.compact
    assert_includes runs,
                    %(bundle exec scripts/version-check/version-check "$VERSION_CHECK" "$TMUX_VERSION")
    assert_equal "${{ matrix.check }}", job.fetch("env").fetch("VERSION_CHECK")
    assert_equal "${{ matrix.tmux }}", job.fetch("env").fetch("TMUX_VERSION")
  end

  def test_supported_cells_and_the_development_build_name_their_lane
    %w[cell development].each do |name|
      assert_equal "supported",
                   WORKFLOW
                     .fetch("jobs")
                     .fetch(name)
                     .fetch("env")
                     .fetch("LIBTMUX_VERSION_CHECK_EXPECT"),
                   name
    end
  end

  def test_no_job_runs_on_macos
    runners = WORKFLOW.fetch("jobs").values.map { |job| job.fetch("runs-on") }
    refute_empty runners
    runners.each { |runner| refute_match(/macos/i, runner.to_s) }
    assert_equal ["linux"], MANIFEST.fetch("systems")
    CIPlan::RUNNERS.each { |runner| refute_match(/macos/i, runner) }
  end

  def test_the_cell_names_follow_the_plan
    result = CIPlan.plan(MANIFEST, event: "workflow_dispatch", scope: "full")
    template = WORKFLOW.fetch("jobs").fetch("cell").fetch("name")
    names =
      result
        .fetch("cells")
        .map do |cell|
          template.gsub(/\$\{\{ matrix\.(\w+) \}\}/) { cell.fetch(Regexp.last_match(1)) }
        end
    expected = CIPlan.job_names(result).grep(%r{\Alinux /})
    assert_equal expected.sort, names.sort
  end

  def test_the_release_workflow_keeps_its_own_dry_run_and_the_push_check
    prepare = RELEASE.fetch("jobs").fetch("prepare")
    runs = prepare.fetch("steps").map { |step| step["run"].to_s }
    assert_includes runs.join("\n"), "scripts/release/release-ci check"
    assert_includes runs.join("\n"), "release:dry_run"
  end

  # The retry logic lives in scripts/release/release-ci, where a test covers it,
  # so the step is one command and the workflow holds no gh call of its own.
  def test_the_release_retry_step_runs_the_tested_script_and_no_gh_call
    steps = RELEASE.fetch("jobs").fetch("prepare").fetch("steps")
    restore = steps.find { |step| step["id"] == "restore" }
    refute_nil restore
    assert_equal "bundle exec scripts/release/release-ci restore pkg/release", restore.fetch("run")
    RELEASE
      .fetch("jobs")
      .each_value do |job|
        job.fetch("steps", []).each { |step| refute_match(/\bgh\s/, step["run"].to_s) }
      end
    gate =
      steps.find do |step|
        step.dig("with", "name") == ReleaseCI::ARTIFACT &&
          step["uses"].to_s.start_with?("actions/upload-artifact@")
      end
    assert_equal "steps.restore.outputs.retained != 'true'", gate.fetch("if")
  end

  def test_the_names_the_retry_script_looks_for_are_the_workflows
    publish = RELEASE.fetch("jobs").fetch("publish")
    assert_equal ReleaseCI::PUBLISH_JOB, publish.fetch("name")
    assert_includes publish.fetch("steps").map { |step| step["name"] }, ReleaseCI::PUBLISH_STEP
  end
end
