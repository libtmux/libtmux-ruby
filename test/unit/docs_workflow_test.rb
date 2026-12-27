# frozen_string_literal: true

require_relative "../test_helper"
require "yaml"

class DocsWorkflowTest < Minitest::Test
  def workflow(name = "docs.yml")
    YAML.load_file(File.expand_path("../../.github/workflows/#{name}", __dir__))
  end

  def jobs = workflow.fetch("jobs")

  def test_preview_publication_uses_the_preview_role_and_environment
    publish = jobs.fetch("publish")

    assert_equal true, jobs.fetch("build").fetch("with").fetch("publish-previews")
    assert_equal "${{ secrets[matrix.kind == 'pr' && 'LIBTMUX_DOCS_PREVIEW_ROLE_ARN' || 'LIBTMUX_DOCS_ROLE_ARN'] }}",
      publish.fetch("secrets").fetch("role-arn")
    assert_equal "${{ matrix.kind == 'pr' && 'docs-preview' || 'docs' }}", publish.fetch("with").fetch("environment")
    assert_equal true, publish.fetch("with").fetch("require-current-pr")
  end

  def test_the_build_and_the_publisher_use_one_full_commit
    build, publish = jobs.values_at("build", "publish").map { |job| job.fetch("uses") }

    assert_match(%r{\Alibtmux/docs/\.github/workflows/port-docs\.yml@[0-9a-f]{40}\z}, build)
    assert_equal build.split("@").last, publish.split("@").last
    assert publish.start_with?("libtmux/docs/.github/workflows/reusable-deploy.yml@")
  end

  def test_every_release_tag_rebuilds_the_one_published_tree
    triggers = workflow.fetch("on") { workflow.fetch(true) }

    assert_equal({"branches" => ["master"], "tags" => ["v*"]}, triggers.fetch("push"))
    assert_equal %w[publish source-ref], triggers.dig("workflow_dispatch", "inputs").keys.sort
    assert_equal "${{ matrix.tree }}", jobs.dig("publish", "with", "path-prefix")
  end

  def test_publish_concurrency_is_isolated_from_pr_builds
    refute workflow.key?("concurrency")
    assert_equal "${{ github.event_name == 'pull_request' }}", jobs.dig("build", "concurrency", "cancel-in-progress")
    assert_equal "docs-deploy-${{ github.repository }}", jobs.dig("publish", "concurrency", "group")
    assert_equal "max", jobs.dig("publish", "concurrency", "queue")
  end

  def test_preview_cleanup_gates_on_same_repository_pull_request_close
    cleanup = workflow("docs-preview-cleanup.yml")
    triggers = cleanup.fetch("on") { cleanup.fetch(true) }
    assert_equal ["closed"], triggers.dig("pull_request", "types")
    refute triggers.key?("pull_request_target")
    job = cleanup.fetch("jobs").fetch("cleanup")
    assert_equal "github.event.pull_request.head.repo.full_name == github.repository", job.fetch("if")
    assert_includes job.fetch("steps").last.fetch("run"), 'aws s3 rm "s3://$BUCKET/pr-ruby-$PR/" --recursive'
  end
end
