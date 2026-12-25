# frozen_string_literal: true

require "spec_helper"
require "pathname"
require "timeout"
require "tmpdir"

describe WorkflowPins do
  let(:root) { Pathname.new(Dir.mktmpdir("cpflow-workflow-pins")) }
  let(:pins) { described_class.new(root, installed: "6.4.0") }
  let(:sha) { "4c1d987d66e3f9707d7628235ffdb0dfa6a5d266" }

  after { FileUtils.remove_entry(root.to_s) }

  def write_workflow(contents, name: "cpflow-deploy-review-app.yml")
    path = root.join(".github/workflows", name)
    FileUtils.mkdir_p(path.dirname)
    path.write(contents, encoding: "UTF-8")
  end

  def write_uses(ref)
    write_workflow(<<~YAML)
      jobs:
        deploy:
          uses: shakacode/control-plane-flow/.github/workflows/cpflow-deploy-review-app.yml@#{ref}
    YAML
  end

  def older_versions
    pins.older.transform_values(&:to_s)
  end

  it "reads the release from a tag or from the comment beside a commit SHA" do
    ["v6.2.0", "#{sha} # v6.2.0", "#{sha}  #v6.2.0 pinned for review", "#{sha} # v6.2.0\r"].each do |ref|
      write_uses(ref)

      versions = described_class.new(root, installed: "6.4.0").older.transform_values(&:to_s)
      expect(versions).to eq("cpflow-deploy-review-app.yml" => "6.2.0"), ref
    end
  end

  it "compares prereleases written with a dash or a dot" do
    %w[v6.4.0-rc.1 v6.4.0.rc.1].each do |ref|
      write_uses(ref)

      expect(described_class.new(root, installed: "6.4.0").older).not_to be_empty, ref
      expect(described_class.new(root, installed: "6.4.0.rc.1").older).to be_empty, ref
    end
  end

  it "treats a current release as neither older nor newer" do
    ["v6.4.0", "#{sha} # v6.4.0"].each do |ref|
      write_uses(ref)
      current = described_class.new(root, installed: "6.4.0")

      expect([current.older, current.newer, current.unknown]).to all(be_empty)
    end
  end

  it "never calls an unlabelled SHA or a branch older" do
    [sha, "main", "main # v6.2.0", "#{sha} # reviewed", "#{sha} # v6.2.0-"].each do |ref|
      write_uses(ref)
      unlabelled = described_class.new(root, installed: "6.4.0")

      expect(unlabelled.older).to be_empty, ref
      expect(unlabelled.unknown).to eq(["cpflow-deploy-review-app.yml"]), ref
    end
  end

  it "reads a workflow that contains dates, times and symbols" do
    write_uses("v6.2.0\n    env:\n      DAY: 2025-01-01\n      AT: 2025-01-01T10:00:00Z\n      DISPLAY: :99")

    expect(older_versions).to eq("cpflow-deploy-review-app.yml" => "6.2.0")
  end

  it "uses the oldest pin in a promotion workflow, including its checkout and action pins" do
    name = "cpflow-promote-staging-to-production.yml"
    write_workflow(<<~YAML, name: name)
      # uses: shakacode/control-plane-flow/.github/workflows/#{name}@v1.0.0
      jobs:
        promote-to-production:
          steps:
            - name: Checkout control-plane-flow actions — ✓
              uses: actions/checkout@v7
              with:
                repository: shakacode/control-plane-flow
                ref: #{sha} # v5.2.0
            - uses: "shakacode/control-plane-flow/.github/actions/cpflow-validate-config@v6.4.0"
            - with:
                control_plane_flow_ref: shakacode/control-plane-flow/.github/workflows/#{name}@#{sha}
    YAML

    expect(older_versions).to eq(name => "5.2.0")
    expect(pins).to be_commit_sha
  end

  it "ignores a ref that GitHub never runs" do
    old = "shakacode/control-plane-flow/.github/workflows/cpflow-deploy-review-app.yml@v6.2.0"
    write_workflow(<<~YAML)
      name: Deploy # formerly #{old}
      # uses: #{old}
      jobs:
        deploy:
          name: replaces #{old}
          env:
            uses: #{old}
          strategy:
            matrix:
              include:
                - repository: shakacode/control-plane-flow
                  ref: v6.2.0
          uses: #{old.sub('v6.2.0', 'v6.4.0')}
        report:
          steps:
            - uses: example/report@v1
              with:
                repository: shakacode/control-plane-flow
                ref: v6.2.0
                control_plane_flow_ref: #{old}
    YAML

    expect(older_versions).to be_empty
  end

  it "reads a workflow that quotes a commit SHA and a release in another value" do
    ["name: \"Build", "env:\n      REF: \"", "env:\n      ref: '"].each do |start|
      write_uses("v6.2.0\n    #{start}#{sha} # v6.4.0 snapshot#{start[-1] == "'" ? "'" : '"'}")

      expect(described_class.new(root, installed: "6.4.0").older).not_to be_empty, start
    end
  end

  it "reads a workflow whose multi-line value looks like a labelled ref" do
    write_uses("v6.2.0\n    name: \"Snapshot\n      ref: #{sha} # v6.4.0 snapshot\"")

    expect(older_versions).to eq("cpflow-deploy-review-app.yml" => "6.2.0")
  end

  it "reads the label beside a quoted ref" do
    ['"', "'"].each do |quote|
      write_workflow("jobs:\n  a:\n    uses: #{quote}shakacode/control-plane-flow/x.yml@#{sha}#{quote} # v6.2.0\n")

      expect(described_class.new(root, installed: "6.4.0").older).not_to be_empty, quote
    end
  end

  it "takes a SHA's release only from the pin that uses it" do
    mentions = ["# uses: shakacode/control-plane-flow/x@", "env: { ref: ", "env:\n      ref: "]
    { " # v6.4.0" => [0, 0], " # v6.2.0" => [1, 0], "" => [0, 1] }.each do |label, (older, unknown)|
      mentions.product(["v6.2.0", "v6.4.0"]).each do |mention, other|
        ending = mention.include?("{") ? " }" : ""
        write_uses("#{sha}#{label}\n    #{mention}#{sha}#{ending} # #{other}")
        result = described_class.new(root, installed: "6.4.0")

        expect([result.older.size, result.unknown.size]).to eq([older, unknown]), "#{label} #{mention} #{other}"
      end
    end
  end

  it "reads the setup input of cpflow's own action, including the cpflow 6.0.0 copies" do
    name = "cpflow-promote-staging-to-production.yml"
    workflow = <<~YAML
      jobs:
        promote-to-production:
          steps:
            - uses: actions/checkout@v7
              with:
                repository: shakacode/control-plane-flow
                ref: "#{sha}" # v6.4.0
            - uses: ./.cpflow/.github/actions/cpflow-setup-environment
              with:
                control_plane_flow_ref: shakacode/control-plane-flow/.github/workflows/#{name}@v6.2.0
    YAML
    [workflow, workflow.sub("./.cpflow/.github", "./.github")].each do |contents|
      write_workflow(contents, name: name)

      expect(described_class.new(root, installed: "6.4.0").older.keys).to eq([name])
    end
  end

  it "finds a checkout pin wherever its keys are" do
    [
      ["repository: shakacode/control-plane-flow", "path: .cpflow", "ref: v6.2.0"],
      ["ref: '#{sha}' # v6.2.0", "path: .cpflow", "repository: shakacode/control-plane-flow"]
    ].each do |keys|
      step = ["- uses: actions/checkout@v7", "  with:", *keys.map { |key| "    #{key}" }]
      write_workflow("jobs:\n  promote:\n    steps:\n#{step.map { |line| "      #{line}\n" }.join}")

      expect(described_class.new(root, installed: "6.4.0").older).not_to be_empty, keys.inspect
    end
  end

  it "cannot tell the release of invalid YAML or an empty checkout ref" do
    checkout = <<~YAML
      jobs:
        promote:
          steps:
            - uses: actions/checkout@v7
              with:
                repository: shakacode/control-plane-flow
    YAML
    ["on: [unbalanced\n", "on: *undefined\n", "#{checkout}          ref: ''\n", checkout].each do |contents|
      write_workflow(contents)
      unreadable = described_class.new(root, installed: "6.4.0")

      expect([unreadable.older, unreadable.newer]).to all(be_empty), contents
      expect(unreadable.unknown).to eq(["cpflow-deploy-review-app.yml"]), contents
    end
  end

  it "still reports an unreadable pin beside a readable one" do
    { "v6.4.0" => [[], true], "v6.5.0" => [[], true], "v6.2.0" => [["6.2.0"], false] }.each do |ref, (older, unknown)|
      write_uses("#{ref}\n  preview:\n    uses: shakacode/control-plane-flow/x.yml@#{sha}")
      result = described_class.new(root, installed: "6.4.0")

      expect(result.older.values.map(&:to_s)).to eq(older), ref
      expect(result.unknown.any?).to be(unknown), ref
    end
  end

  it "reports a pin that isn't text as unreadable without expanding it" do
    # Each level doubles the text, so converting this value to a string would never finish.
    levels = (1..60).map { |level| "a#{level}: &a#{level} [*a#{level - 1}, *a#{level - 1}]\n" }.join
    steps = [
      "- uses: *a60",
      "- { uses: actions/checkout@v7, with: { repository: shakacode/control-plane-flow, ref: *a60 } }",
      "- { uses: ./.cpflow/.github/actions/cpflow-setup-environment, with: { control_plane_flow_ref: *a60 } }"
    ]
    steps.each do |step|
      write_workflow("a0: &a0 [x]\n#{levels}jobs:\n  deploy:\n    steps:\n      #{step}\n")

      unknown = Timeout.timeout(5) { described_class.new(root, installed: "6.4.0").unknown }
      expect(unknown).to eq(["cpflow-deploy-review-app.yml"]), step
    end
  end

  it "reports a workflow it isn't allowed to read" do
    write_uses("v6.2.0")
    denied = root.join(".github/workflows/cpflow-deploy-review-app.yml").to_s
    allow(File).to receive(:read).and_call_original
    allow(File).to receive(:read).with(denied, any_args).and_raise(Errno::EACCES)

    expect(pins.unknown).to eq(["cpflow-deploy-review-app.yml"])
  end

  it "ignores app-owned workflows and files cpflow does not generate" do
    write_workflow("on: push\n")
    write_workflow("uses: shakacode/control-plane-flow/.github/workflows/x.yml@v1.0.0\n", name: "other.yml")

    expect([pins.older, pins.newer, pins.unknown]).to all(be_empty)
  end
end
