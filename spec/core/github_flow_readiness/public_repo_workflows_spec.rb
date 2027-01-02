# frozen_string_literal: true

require "spec_helper"
require "open3"
require "pathname"
require "tmpdir"

describe GithubFlowReadiness::PublicRepoWorkflows do
  let(:playground) { Pathname.new(Dir.mktmpdir("cpflow-public-repo-workflows")) }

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
      expect(described_class.affected_workflows(playground)).to eq(
        %w[cpflow-delete-review-app.yml cpflow-review-app-help.yml]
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

      expect(described_class.affected_workflows(playground)).to eq(%w[cpflow-delete-review-app.yml])
    end

    it "returns an empty list when existing cpflow workflows do not use pull_request_target" do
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

      expect(described_class.affected_workflows(playground)).to eq([])
    end

    it "handles string-form triggers and skips unreadable workflow YAML" do
      write_workflow("cpflow-review-app-help.yml", "on: pull_request_target\n")
      write_workflow("cpflow-delete-review-app.yml", ":\n  - [invalid\n")

      expect(described_class.affected_workflows(playground)).to eq(%w[cpflow-review-app-help.yml])
    end
  end
end
