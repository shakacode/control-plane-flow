# frozen_string_literal: true

require "spec_helper"
require "open3"
require "pathname"
require "tmpdir"

describe GithubFlowReadiness::PublicRepoPolicy do
  let(:playground) { Pathname.new(Dir.mktmpdir("cpflow-public-repo-policy")) }

  after do
    FileUtils.remove_entry(playground.to_s) if playground.exist?
  end

  def write_workflow(name, content)
    path = playground.join(".github/workflows", name)
    FileUtils.mkdir_p(path.dirname)
    path.write(content)
  end

  describe ".parse_github_repository" do
    it "parses HTTPS and SSH github.com remotes" do
      expect(described_class.parse_github_repository("https://github.com/shakacode/control-plane-flow.git"))
        .to eq("shakacode/control-plane-flow")
      expect(described_class.parse_github_repository("https://github.com/shakacode/control-plane-flow/"))
        .to eq("shakacode/control-plane-flow")
      expect(described_class.parse_github_repository("git@github.com:shakacode/control-plane-flow.git"))
        .to eq("shakacode/control-plane-flow")
      expect(described_class.parse_github_repository("ssh://git@github.com/shakacode/control-plane-flow.git"))
        .to eq("shakacode/control-plane-flow")
      expect(described_class.parse_github_repository("https://x-access-token@github.com/shakacode/app.repo.git"))
        .to eq("shakacode/app.repo")
    end

    it "returns nil for non-github.com or invalid remotes" do
      expect(described_class.parse_github_repository("https://gitlab.com/shakacode/app.git")).to be_nil
      expect(described_class.parse_github_repository("git@github.enterprise.local:org/repo.git")).to be_nil
      expect(described_class.parse_github_repository("https://github.com/org/repo/extra")).to be_nil
      expect(described_class.parse_github_repository("https://github.com/../repo")).to be_nil
      expect(described_class.parse_github_repository("")).to be_nil
      expect(described_class.parse_github_repository(nil)).to be_nil
    end
  end

  describe ".origin_repository" do
    it "returns nil when root_path has no .git entry" do
      expect(described_class.origin_repository(playground)).to be_nil
    end

    it "reads the local origin remote from a git repository" do
      _, status = Open3.capture2("git", "-C", playground.to_s, "init", "-q")
      expect(status.success?).to be(true)
      _, status = Open3.capture2(
        "git", "-C", playground.to_s, "remote", "add", "origin", "git@github.com:shakacode/demo-app.git"
      )
      expect(status.success?).to be(true)

      expect(described_class.origin_repository(playground)).to eq("shakacode/demo-app")
    end
  end

  describe ".affected_workflows" do
    it "falls back to shipped templates before cpflow workflows are generated" do
      workflows = described_class.affected_workflows(playground)

      expect(workflows).to eq(
        ".github/workflows/cpflow-delete-review-app.yml" => %w[pull_request_target issue_comment workflow_dispatch],
        ".github/workflows/cpflow-review-app-help.yml" => %w[pull_request_target]
      )
    end

    it "inspects existing generated cpflow workflows instead of templates" do
      write_workflow("cpflow-delete-review-app.yml", <<~YAML)
        name: Delete Review App
        on:
          pull_request_target:
            types: [closed]
          workflow_dispatch:
      YAML
      write_workflow("cpflow-review-app-help.yml", <<~YAML)
        name: Show Review App Commands on PR Open
        on:
          pull_request:
            types: [opened]
      YAML

      expect(described_class.affected_workflows(playground)).to eq(
        ".github/workflows/cpflow-delete-review-app.yml" => %w[pull_request_target workflow_dispatch]
      )
    end

    it "returns an empty hash when existing cpflow workflows do not use pull_request_target" do
      write_workflow("cpflow-deploy-staging.yml", <<~YAML)
        name: Deploy Staging
        "on":
          push:
            branches: [main]
      YAML
      write_workflow("cpflow-delete-review-app.yml", <<~YAML)
        name: Delete Review App
        "on": [pull_request, workflow_dispatch]
      YAML

      expect(described_class.affected_workflows(playground)).to eq({})
    end

    it "handles string-form triggers and skips unreadable workflow YAML" do
      write_workflow("cpflow-review-app-help.yml", "on: pull_request_target\n")
      write_workflow("cpflow-delete-review-app.yml", ":\n  - [invalid\n")

      expect(described_class.affected_workflows(playground)).to eq(
        ".github/workflows/cpflow-review-app-help.yml" => %w[pull_request_target]
      )
    end
  end

  describe ".evaluate_policies" do
    let(:affected_workflows) do
      {
        ".github/workflows/cpflow-delete-review-app.yml" => %w[pull_request_target issue_comment workflow_dispatch],
        ".github/workflows/cpflow-review-app-help.yml" => %w[pull_request_target]
      }
    end

    def build_policy(enforcement: "active", include_paths: [], exclude_paths: [], allowed_events: [])
      {
        "enforcement" => enforcement,
        "conditions" => { "workflow_path" => { "include" => include_paths, "exclude" => exclude_paths } },
        "rules" => [{ "type" => "restrict_action_events", "parameters" => { "allowed_events" => allowed_events } }]
      }
    end

    it "passes when an active policy covers both workflows and all declared events" do
      policy = build_policy(
        include_paths: [
          ".github/workflows/cpflow-delete-review-app.yml",
          ".github/workflows/cpflow-review-app-help.yml"
        ],
        allowed_events: %w[pull_request_target issue_comment workflow_dispatch]
      )

      evaluation = described_class.evaluate_policies([policy], affected_workflows)

      expect(evaluation[:missing_pull_request_target]).to be_empty
      expect(evaluation[:missing_other_events]).to be_empty
    end

    it "ignores evaluate-mode and disabled policies" do
      policies = [
        build_policy(
          enforcement: "evaluate",
          include_paths: ["~ALL"],
          allowed_events: %w[pull_request_target issue_comment workflow_dispatch]
        ),
        build_policy(
          enforcement: "disabled",
          include_paths: ["~ALL"],
          allowed_events: %w[pull_request_target issue_comment workflow_dispatch]
        )
      ]

      evaluation = described_class.evaluate_policies(policies, affected_workflows)

      expect(evaluation[:missing_pull_request_target]).to eq(affected_workflows.keys)
      expect(evaluation[:missing_other_events]).to be_empty
    end

    it "supports ~ALL, **, glob patterns, and exclude lists" do
      policy = build_policy(
        include_paths: [".github/workflows/cpflow-*.yml"],
        exclude_paths: [".github/workflows/cpflow-review-app-help.yml"],
        allowed_events: %w[pull_request_target issue_comment workflow_dispatch]
      )

      evaluation = described_class.evaluate_policies([policy], affected_workflows)

      expect(evaluation[:missing_pull_request_target]).to eq([".github/workflows/cpflow-review-app-help.yml"])
      expect(evaluation[:missing_other_events]).to be_empty
    end

    it "reports other declared events omitted by a restrict_action_events allowlist" do
      policy = build_policy(
        include_paths: ["~ALL"],
        allowed_events: %w[pull_request_target]
      )

      evaluation = described_class.evaluate_policies([policy], affected_workflows)

      expect(evaluation[:missing_pull_request_target]).to be_empty
      expect(evaluation[:missing_other_events]).to eq(
        ".github/workflows/cpflow-delete-review-app.yml" => %w[issue_comment workflow_dispatch]
      )
    end

    it "intersects allowed_events when multiple active policies target the same workflow" do
      policies = [
        build_policy(
          include_paths: [
            ".github/workflows/cpflow-delete-review-app.yml",
            ".github/workflows/cpflow-review-app-help.yml"
          ],
          allowed_events: %w[pull_request_target issue_comment workflow_dispatch]
        ),
        build_policy(
          include_paths: ["**"],
          allowed_events: %w[pull_request_target workflow_dispatch]
        )
      ]

      evaluation = described_class.evaluate_policies(policies, affected_workflows)

      expect(evaluation[:missing_pull_request_target]).to be_empty
      expect(evaluation[:missing_other_events]).to eq(
        ".github/workflows/cpflow-delete-review-app.yml" => %w[issue_comment]
      )
    end

    it "treats active policies omitting workflow_path as targeting all workflows" do
      permissive = {
        "enforcement" => "active",
        "conditions" => {},
        "rules" => [
          {
            "type" => "restrict_action_events",
            "parameters" => { "allowed_events" => %w[pull_request_target issue_comment workflow_dispatch] }
          }
        ]
      }

      evaluation = described_class.evaluate_policies([permissive], affected_workflows)

      expect(evaluation[:missing_pull_request_target]).to be_empty
      expect(evaluation[:missing_other_events]).to be_empty
    end

    it "blocks when an active policy without workflow_path restricts events to push and pull_request" do
      cpflow_policy = build_policy(
        include_paths: [
          ".github/workflows/cpflow-delete-review-app.yml",
          ".github/workflows/cpflow-review-app-help.yml"
        ],
        allowed_events: %w[pull_request_target issue_comment workflow_dispatch]
      )
      restrictive_all_workflows = {
        "enforcement" => "active",
        "rules" => [
          {
            "type" => "restrict_action_events",
            "parameters" => { "allowed_events" => %w[push pull_request] }
          }
        ]
      }

      evaluation = described_class.evaluate_policies([cpflow_policy, restrictive_all_workflows], affected_workflows)

      expect(evaluation[:missing_pull_request_target]).to eq(affected_workflows.keys)
      expect(evaluation[:missing_other_events]).to be_empty
    end

    it "rejects policies with malformed non-hash workflow_path conditions" do
      malformed = {
        "enforcement" => "active",
        "conditions" => { "workflow_path" => "not-a-hash" },
        "rules" => [
          {
            "type" => "restrict_action_events",
            "parameters" => { "allowed_events" => %w[pull_request_target issue_comment workflow_dispatch] }
          }
        ]
      }

      evaluation = described_class.evaluate_policies([malformed], affected_workflows)

      expect(evaluation[:missing_pull_request_target]).to eq(affected_workflows.keys)
    end

    it "treats an empty include array as matching all workflows not excluded" do
      permissive_empty_include = build_policy(
        include_paths: [],
        exclude_paths: [".github/workflows/cpflow-review-app-help.yml"],
        allowed_events: %w[pull_request_target issue_comment workflow_dispatch]
      )

      evaluation = described_class.evaluate_policies([permissive_empty_include], affected_workflows)

      expect(evaluation[:missing_pull_request_target]).to eq([".github/workflows/cpflow-review-app-help.yml"])
      expect(evaluation[:missing_other_events]).to be_empty
    end

    it "blocks when a restrictive policy uses an empty include array alongside the documented policy" do
      cpflow_policy = build_policy(
        include_paths: [
          ".github/workflows/cpflow-delete-review-app.yml",
          ".github/workflows/cpflow-review-app-help.yml"
        ],
        allowed_events: %w[pull_request_target issue_comment workflow_dispatch]
      )
      restrictive_empty_include = build_policy(
        include_paths: [],
        exclude_paths: [],
        allowed_events: %w[push pull_request]
      )

      evaluation = described_class.evaluate_policies([cpflow_policy, restrictive_empty_include], affected_workflows)

      expect(evaluation[:missing_pull_request_target]).to eq(affected_workflows.keys)
      expect(evaluation[:missing_other_events]).to be_empty
    end

    it "rejects policies with missing or non-array include in workflow_path" do
      missing_include = {
        "enforcement" => "active",
        "conditions" => { "workflow_path" => { "exclude" => [] } },
        "rules" => [
          {
            "type" => "restrict_action_events",
            "parameters" => { "allowed_events" => %w[pull_request_target issue_comment workflow_dispatch] }
          }
        ]
      }

      evaluation = described_class.evaluate_policies([missing_include], affected_workflows)

      expect(evaluation[:missing_pull_request_target]).to eq(affected_workflows.keys)
    end
  end
end
