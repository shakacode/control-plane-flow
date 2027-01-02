# frozen_string_literal: true

require "spec_helper"
require "yaml"

RSpec.describe "Claude mention workflow" do # rubocop:disable RSpec/DescribeClass
  let(:workflow) do
    YAML.safe_load_file(
      File.expand_path("../.github/workflows/claude.yml", __dir__),
      aliases: true
    )
  end

  let(:triggers) { workflow.fetch("on", workflow[true]) }
  let(:authorize_job) { workflow.fetch("jobs").fetch("authorize_claude_actor") }
  let(:claude_job) { workflow.fetch("jobs").fetch("claude") }

  describe "bot filtering and actor permission gate" do
    it "skips bot senders and bot authors across every workflow trigger", :aggregate_failures do
      normalized_if = authorize_job.fetch("if").gsub(/\s+/, " ").strip
      expected_clauses = [
        "(github.event_name == 'issue_comment' && github.event.comment.user.type != 'Bot' " \
        "&& contains(github.event.comment.body, '@claude'))",
        "(github.event_name == 'pull_request_review_comment' && github.event.comment.user.type != 'Bot' " \
        "&& contains(github.event.comment.body, '@claude'))",
        "(github.event_name == 'pull_request_review' && github.event.review.user.type != 'Bot' " \
        "&& contains(github.event.review.body, '@claude'))",
        "(github.event_name == 'issues' && github.event.issue.user.type != 'Bot' " \
        "&& (contains(github.event.issue.body, '@claude') || contains(github.event.issue.title, '@claude')))"
      ]

      expect(triggers.keys).to contain_exactly(
        "issue_comment",
        "pull_request_review_comment",
        "issues",
        "pull_request_review"
      )
      expect(normalized_if).to eq("github.event.sender.type != 'Bot' && ( #{expected_clauses.join(' || ')} )")
    end

    it "keeps the write/admin collaborator permission gate for human actors and requesters", :aggregate_failures do
      permission_step = authorize_job.fetch("steps").find { |step| step["id"] == "permission-gate" }
      script = permission_step.fetch("with").fetch("script")

      expect(authorize_job.fetch("permissions")).to eq("contents" => "read")
      expect(authorize_job.fetch("outputs")).to eq("authorized" => "${{ steps.permission-gate.outputs.authorized }}")
      expect(script).to include(
        "github.rest.repos.getCollaboratorPermissionLevel",
        "['admin', 'write'].includes(permission.permission)",
        "hasWriteAccessFor(actor)",
        "hasWriteAccessFor(requester)",
        "core.setOutput('authorized', 'false')",
        "core.setFailed(",
        "core.setOutput('authorized', 'true')"
      )
    end
  end

  describe "claude job permissions and gating" do
    it "grants write access for comments while keeping contents read-only and gated", :aggregate_failures do
      checkout_step = claude_job.fetch("steps").find { |step| step["name"] == "Checkout repository" }
      claude_step = claude_job.fetch("steps").find { |step| step["id"] == "claude" }

      expect(workflow.fetch("permissions")).to eq({})
      expect(claude_job.fetch("needs")).to eq("authorize_claude_actor")
      expect(claude_job.fetch("if")).to eq("needs.authorize_claude_actor.outputs.authorized == 'true'")
      expect(claude_job.fetch("permissions")).to eq(
        "contents" => "read",
        "pull-requests" => "write",
        "issues" => "write",
        "id-token" => "write",
        "actions" => "read",
        "checks" => "read",
        "statuses" => "read"
      )
      expect(checkout_step.fetch("with")).to include("persist-credentials" => false)
      expect(claude_step.fetch("with")).to include(
        "github_token" => "${{ github.token }}",
        "claude_args" => "--permission-mode acceptEdits"
      )
    end
  end
end
