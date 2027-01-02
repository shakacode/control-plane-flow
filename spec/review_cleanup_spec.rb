# frozen_string_literal: true

require "spec_helper"
require "yaml"

RSpec.describe ReviewCleanup do
  let(:app) { "preview-42" }
  let(:controlplane) { instance_double(Controlplane, org: "example") }
  let(:cleanup) { described_class.new(controlplane, app) }

  it "uses the same owner and receipt from acquisition through release" do
    calls = []
    allow(cleanup).to receive(:system) { |*args| calls << args }
    cleanup.with_lock { |locked| locked.stop(%w[web cache]) }

    expect(calls.map { |args| args[3] }).to eq(%w[acquire stop release])
    expect(calls.map { |args| args[4, 8] }.uniq.length).to eq(1)
    expect(JSON.parse(calls[1].last).fetch("images")).to eq("web" => "web", "cache" => "cache")
  end

  it "releases a verified lock after a failed age lookup" do
    calls = []
    allow(cleanup).to receive(:system) { |*args| calls << args[3] }
    expect { cleanup.with_lock { raise "lookup failed" } }.to raise_error(/lookup failed/)
    expect(calls).to eq(%w[acquire release])
  end

  it "does not release on an interrupted stop" do
    allow(cleanup).to receive(:system) { |*args| args[3] == "acquire" || Kernel.system("exit 1") }
    expect { cleanup.with_lock { |locked| locked.stop(["web"]) } }.to raise_error(/Inspect the deployment lock/)
    expect(cleanup).to have_received(:system).twice
  end

  it "does not release when a running stop helper is terminated by a signal" do
    calls = []
    allow(cleanup).to receive(:system) do |*args|
      calls << args[3]
      args[3] == "stop" ? Kernel.system("sh", "-c", "kill -TERM $$") : true
    end
    expect { cleanup.with_lock { |locked| locked.stop(["web"]) } }.to raise_error(/Inspect the deployment lock/)
    expect(calls).to eq(%w[acquire stop])
  end

  it "does not release when cleanup is interrupted while the stop helper is running" do
    calls = []
    allow(cleanup).to receive(:system) do |*args|
      calls << args[3]
      raise Interrupt if args[3] == "stop"

      true
    end
    expect { cleanup.with_lock { |locked| locked.stop(["web"]) } }.to raise_error(Interrupt)
    expect(calls).to eq(%w[acquire stop])
  end

  it "releases its lock when a failed stop wrote nothing" do
    calls = []
    allow(cleanup).to receive(:system) do |*args|
      calls << args[3]
      args[3] == "stop" ? Kernel.system("exit #{described_class::NOTHING_WRITTEN}") : true
    end
    expect { cleanup.with_lock { |locked| locked.stop(["web"]) } }.to raise_error(/changed nothing/)
    expect(calls).to eq(%w[acquire stop release])
  end

  it "releases its lock when the stop helper cannot start" do
    calls = []
    allow(cleanup).to receive(:system) do |*args|
      calls << args[3]
      args[3] == "stop" ? Kernel.system("/nonexistent-cpflow-stop-helper") : true
    end
    expect { cleanup.with_lock { |locked| locked.stop(["web"]) } }.to raise_error(/changed nothing/)
    expect(calls).to eq(%w[acquire stop release])
  end

  it "releases its lock when starting the stop helper raises a system call error" do
    calls = []
    allow(cleanup).to receive(:system) do |*args|
      calls << args[3]
      raise Errno::EAGAIN if args[3] == "stop"

      true
    end
    expect { cleanup.with_lock { |locked| locked.stop(["web"]) } }.to raise_error(/changed nothing/)
    expect(calls).to eq(%w[acquire stop release])
  end

  it "rejects a collision before inspecting the app" do
    allow(cleanup).to receive(:system).and_return(false)
    expect { cleanup.with_lock { raise "unexpected inspection" } }.to raise_error(/Inspect the deployment lock/)
    expect(cleanup).to have_received(:system).once
  end

  it "runs the offline workload state transitions and rollout checks" do
    output, status = Open3.capture2e("python3", "-B", File.expand_path("review_workloads_test.py", __dir__))
    expect(status.success?).to be(true), output
  end

  it "keeps deletion and recorded stops mutually exclusive" do
    path = File.expand_path("../.github/workflows/cpflow-cleanup-stale-review-apps.yml", __dir__)
    workflow = YAML.safe_load_file(path)
    inputs = workflow.fetch("on", workflow[true]).dig("workflow_call", "inputs")
    expect(inputs.fetch("record_stops")).to include("default" => false, "type" => "boolean")
    steps = workflow.dig("jobs", "cleanup", "steps").to_h { |step| [step["name"], step] }
    stop, delete = steps.values_at("Record stale review app stops", "Remove stale review apps")
    expect(stop.fetch("if")).to eq("inputs.record_stops")
    expect(stop.fetch("run")).to include("--mode=stop --record-stops")
    expect(delete.fetch("if")).to include("!inputs.record_stops")
  end

  describe "the age marker on ordinary start and stop" do
    let(:client) { Controlplane.new(instance_double(Config, app: app, org: nil)) }

    def marker_after(tag, suspend: true, **options)
      row = { "id" => "id-web", "version" => 5, "tags" => { "cpflow/age-stop" => tag, "team" => "a" },
              "spec" => { "defaultOptions" => { "suspend" => true } } }
      allow(client).to receive_messages(fetch_workload!: row, fetch_workload: row)
      sent = nil
      allow(client.api).to receive(:update_workload) { |data:, **| sent = data }
      client.set_workload_suspend("web", suspend, app, **options)
      expect(sent.dig("tags", "team")).to eq("a")
      sent.dig("tags", "cpflow/age-stop")
    end

    it "invalidates every record of this workload, even when already suspended" do
      # A record one version ahead could match once this very update raises the version.
      %w[id-web:5 id-web:4 id-web:6].each { |record| expect(marker_after(record)).to eq("manual") }
      expect(marker_after("id-web:5", suspend: false)).to eq("manual")
      expect(marker_after("manual")).to eq("manual")
    end

    it "adds no marker to a workload without tags" do
      row = { "id" => "id-web", "spec" => { "defaultOptions" => {} } }
      allow(client).to receive(:fetch_workload!).and_return(row)
      allow(client.api).to receive(:update_workload)
      client.set_workload_suspend("web", true)
      expect(client.api).to have_received(:update_workload)
        .with(org: nil, gvc: app, workload: "web",
              data: { "id" => "id-web", "spec" => { "defaultOptions" => { "suspend" => true } } })
    end

    it "keeps a value that is not a record of this workload" do
      ["nightly", "id-other:5", "id-web", "id-web:0005", "id-web:5:x", "xid-web:5", "id-web:5\nx"].each do |value|
        expect(marker_after(value)).to eq(value) # ps:stop
        expect(marker_after(value, suspend: false)).to eq(value) # ps:start
        expect(marker_after(value, missing_ok: true)).to eq(value) # cleanup-stale-apps --mode=stop
      end
    end
  end

  it "gates recovery, refresh and success under the same optional lock" do
    path = File.expand_path("../.github/workflows/cpflow-deploy-review-app.yml", __dir__)
    steps = YAML.safe_load_file(path).dig("jobs", "deploy", "steps")
    operations = steps.select { |step| step["uses"].to_s.end_with?("/cpflow-review-workloads") }
    expect(operations.map { |step| step.dig("with", "operation") }).to eq(%w[validate resume resume check verify])
    expect(operations).to all(include("if" => include("inputs.review_app_rollout != ''")))
    lock = steps.find { |step| step["id"] == "deploy-lock" }
    expect(lock["if"]).to include("inputs.deployment_lock || inputs.review_app_rollout")
    names = steps.map { |step| step["name"] }
    order = [operations.first["name"], lock["name"], operations[1]["name"], "Build Docker image", operations[2]["name"],
             "Refresh existing review app templates", operations[3]["name"], "Deploy to Control Plane",
             "Wait for deployment health", operations.last["name"], "Finalize deployment status",
             "Release shared deployment lock"].map { |item| names.index(item) }
    expect(order).to eq(order.sort)
  end
end
