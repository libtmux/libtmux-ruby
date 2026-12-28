# frozen_string_literal: true

require_relative "../test_helper"
require "yaml"

class DocsWorkflowTest < Minitest::Test
  def workflow(name = "docs.yml")
    YAML.load_file(File.expand_path("../../.github/workflows/#{name}", __dir__))
  end

  def jobs = workflow.fetch("jobs")

  def triggers = workflow.fetch("on") { workflow.fetch(true) }

  def step(job, action)
    jobs.fetch(job).fetch("steps").find { |entry| entry["uses"].to_s.start_with?("#{action}@") }
  end

  def test_the_action_is_pinned_to_one_full_commit
    assert_match(%r{\Alibtmux/docs@[0-9a-f]{40}\z}, step("docs", "libtmux/docs").fetch("uses"))
  end

  def test_only_master_a_release_tag_and_a_maintainer_publish
    publishes = "github.event_name == 'push' || inputs.publish"
    assert_equal({"branches" => ["master"], "tags" => ["v*"]}, triggers.fetch("push"))
    assert_equal false, triggers.dig("workflow_dispatch", "inputs", "publish", "default")
    assert_equal "${{ #{publishes} == true }}", step("docs", "libtmux/docs").dig("with", "publish")
    assert_equal "${{ (#{publishes}) && 'docs' || '' }}", jobs.dig("docs", "environment")
  end

  def test_every_publication_builds_the_newest_master
    ref = "${{ (github.event_name == 'push' || inputs.publish) && 'master' || '' }}"
    assert_equal ref, step("docs", "actions/checkout").dig("with", "ref")
  end

  def test_a_publication_and_a_pull_request_never_cancel_each_other
    group = "docs-${{ (github.event_name == 'push' || inputs.publish) && 'publish' || github.ref }}"
    assert_equal group, workflow.dig("concurrency", "group")
    assert_equal "${{ github.event_name == 'pull_request' }}", workflow.dig("concurrency", "cancel-in-progress")
  end
end
