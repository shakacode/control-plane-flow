# frozen_string_literal: true

require "spec_helper"
require "pathname"
require "tmpdir"

describe Command::AiGithubFlowPrompt, :enable_validations, :without_config_file do
  let(:playground) { Pathname.new(Dir.mktmpdir("cpflow-ai-github-flow-prompt")) }

  after do
    FileUtils.remove_entry(playground.to_s) if playground.exist?
  end

  it "prints the AI rollout prompt with the inferred repo-name app prefix" do
    inside_dir(playground.join("sample-project").tap(&:mkpath)) do
      result = run_cpflow_command(described_class::NAME)
      # The prompt wraps long bullets, so compare phrases against unwrapped text.
      result[:stdout] = result[:stdout].gsub(/\s+/, " ")

      expect(result[:status]).to eq(0)
      expect(result[:stdout]).to include("use the repo's existing `bundle exec cpflow`")
      expect(result[:stdout]).to include("install the published `cpflow` Ruby gem with `gem install cpflow`")
      expect(result[:stdout]).to include("Use the same `cpflow` invocation for the rest of the rollout")
      expect(result[:stdout]).to include("cpflow github-flow-readiness")
      expect(result[:stdout]).to include("repo-name default (`sample-project`)")
      expect(result[:stdout]).to include("cpflow generate-github-actions")
      expect(result[:stdout]).to include("Do not hand-edit duplicated upstream refs")
      expect(result[:stdout]).to include("uses: ...@vX.Y.Z")
      expect(result[:stdout]).to include("production promotion `.cpflow` checkout ref")
      expect(result[:stdout]).to include("`control_plane_flow_ref` setup input")
      expect(result[:stdout]).to include("temporary explicit ref overrides are for unreleased testing")
      expect(result[:stdout]).to include("cpflow update-github-actions")
      expect(result[:stdout]).to include("bin/test-cpflow-github-flow")
      expect(result[:stdout]).to include("cpflow setup-app --skip-post-creation-hook")
      expect(result[:stdout]).to include("cpflow apply-template")
      expect(result[:stdout]).to include("app secret policy")
      expect(result[:stdout]).to include("CPLN_TOKEN_PRODUCTION")
      expect(result[:stdout]).to include("set its autoscaling metric to `disabled`")
      expect(result[:stdout]).to include("enable `capacityAI: true`")
      expect(result[:stdout]).to include("Shared Postgres and other stateful workloads")
      expect(result[:stdout]).to include("supported stateless app/service workloads")
      expect(result[:stdout]).to include("monorepo without an already-decided single app boundary")
      expect(result[:stdout]).to include("DOCKER_BUILD_SSH_KNOWN_HOSTS")
      expect(result[:stdout]).to include("config/shakapacker.yml")
      expect(result[:stdout]).to include("config.auto_load_bundle = true")
      expect(result[:stdout]).to include("Only stop early for a real external blocker")
      expect(result[:stderr]).to be_empty
    end
  end

  it "prints one instruction per bullet under titled sections" do
    lines = described_class.text.lines(chomp: true)

    expect(lines.grep(/:\z/).reject { |line| line.start_with?("-", " ") }).to eq(
      [
        "Before generating anything:",
        "Generate the flow:",
        "Keep the Control Plane Flow source pins together:",
        "When bumping the `cpflow` gem in a downstream repo:",
        "Review apps and workload sizing:",
        "Staging and production:",
        "Docker image and runtime:",
        "Validate and finish:"
      ]
    )
    expect(lines.map(&:length).max).to be <= 100
    expect(lines.grep(/\A- /).length).to eq(39)
  end

  it "keeps the documented prompt identical to the command's prompt" do
    documentation = File.read(File.expand_path("../../docs/ai-github-flow-prompt.md", __dir__))

    expect(documentation[/```text\n(.*?)```/m, 1]).to eq(described_class.text)
  end

  # Issue #515: minimal containers and cron jobs run without a UTF-8 locale.
  it "renders a prompt containing non-ASCII characters without a UTF-8 locale" do
    prompt_path = playground.join("prompt.txt")
    prompt_path.write("Déployez l’app%<prefix_note>s — ✓\n", encoding: "UTF-8")
    stub_const("#{described_class}::PROMPT_PATH", prompt_path.to_s)

    text = with_external_encoding(Encoding::US_ASCII) { described_class.text(app_prefix: "demo") }

    expect(text).to eq("Déployez l’app (`demo`) — ✓\n")
  end

  it "skips startup checks for the local-only prompt command" do
    inside_dir(playground) do
      result = run_cpflow_command(described_class::NAME)

      expect(result[:status]).to eq(0)
      expect(Cpflow::Cli).not_to have_received(:check_cpln_version)
      expect(Cpflow::Cli).not_to have_received(:check_cpflow_version)
    end
  end
end
