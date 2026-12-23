# frozen_string_literal: true

require "cpflow"
require "digest"
require "securerandom"
require "tmpdir"

# Run this file alone via RSpec Specific. No shared suite hooks or stale fixture sweep.
RSpec.describe ReviewCleanup, :slow do
  let(:prefix) { "recovery-#{SecureRandom.hex(8)}" }
  let(:api) { ControlplaneApiDirect.new }
  let(:app) { "#{prefix}-1" }

  def org = ENV.fetch("CPLN_ORG")
  def owner = "rehearsal:#{app}"
  def root = File.expand_path("..", __dir__)
  def gvc = "/org/#{org}/gvc/#{app}"
  def mutex = "/org/#{org}/secret/cpflow-deploy-lock-#{Digest::SHA256.hexdigest(app)[0, 32]}"
  def location = "aws-us-east-2"
  def image = "#{app}:1_#{ENV.fetch('GITHUB_SHA')}"
  def image_path = "/org/#{org}/image/#{image}"
  def policy = JSON.generate(location: location, images: { web: "web" })

  def request(method, path, body = nil)
    policy = ControlplaneApiDirect::SENSITIVE_MUTATION_REQUEST_POLICY
    policy = ControlplaneApiDirect::REQUIRED_SENSITIVE_READ_REQUEST_POLICY if method == :get
    api.call(path, method: method, body: body, request_policy: policy)
  end

  def wait_for
    60.times do |attempt|
      sleep 2 unless attempt.zero?
      return true if yield
    end
    raise "Timed out waiting for #{app}"
  end

  def build_image
    tag = "#{org}.registry.cpln.io/#{image}"
    context = File.join(root, "spec/dummy/bootstrap-image")
    system("docker", "build", "--build-arg", "GIT_COMMIT=#{ENV.fetch('GITHUB_SHA')}", "-t", tag, context,
           exception: true)
    system("docker", "push", tag, exception: true)
    wait_for { request(:get, image_path)&.fetch("name") == image }
  end

  def create_app
    placement = { locationLinks: ["/org/#{org}/location/#{location}"] }
    request(:post, "/org/#{org}/gvc", { name: app, tags: { rehearsal: app }, spec: { staticPlacement: placement } })
    container = { name: "web", image: image_path, cpu: "50m", memory: "64Mi" }
    options = { autoscaling: { minScale: 1, maxScale: 1 }, capacityAI: false }
    spec = { type: "standard", containers: [container], defaultOptions: options }
    request(:post, "#{gvc}/workload", { name: "web", spec: spec })
  end

  def cleanup_stale_apps(dir)
    names = request(:get, "/org/#{org}/gvc").fetch("items").map { |row| row.fetch("name") }
    raise "Unexpected cleanup targets" unless names.grep(/^#{Regexp.escape(prefix)}-/) == [app]

    config = File.join(dir, "controlplane.yml")
    settings = { match_if_app_name_starts_with: true, stale_app_image_deployed_days: 0,
                 app_workloads: ["web"], additional_workloads: [] }
    File.write(config, JSON.generate(apps: { prefix => settings }))
    system({ "CONFIG_FILE_PATH" => config, "CPLN_TOKEN" => ENV.fetch("CPLN_TOKEN_CI") },
           RbConfig.ruby, File.join(root, "bin/cpflow"), "cleanup-stale-apps", "-a", prefix,
           "--org", org, "--mode=stop", "--record-stops", "--yes", exception: true)
  end

  def helper(dir, script, operation, *args)
    system({ "CPLN_TOKEN" => ENV.fetch("CPLN_TOKEN_CI") }, "timeout", "300", "python3", "-B",
           File.join(root, ".github/scripts/#{script}.py"), operation, "--org", org, "--app", app,
           "--receipt", File.join(dir, "receipt.json"), "--owner", owner, *args, exception: true)
  end

  def verify_app(dir, operation)
    helper(dir, "deployment_lock", "acquire")
    yield if block_given?
    args = ["--policy", policy, "--primary", "web"]
    helper(dir, "review_workloads", operation, *args)
    helper(dir, "review_workloads", "verify", *args, "--image", image)
    helper(dir, "deployment_lock", "release")
  end

  def receipt_lock(dir)
    path = File.join(dir, "receipt.json")
    return unless File.exist?(path)

    data = JSON.parse(File.read(path))
    return unless data["org"] == org && data["app"] == app && data["owner"] == owner && !data["id"].to_s.empty?

    [data.fetch("id"), owner]
  end

  # Only delete a retained lock whose exact acquired ID still matches this run's receipt.
  def fixture_lock(dir)
    lock = request(:get, mutex)
    return unless lock

    expected = receipt_lock(dir)
    actual = [lock["id"], lock.dig("tags", "cpflow/deploy-owner")]
    unless expected && lock.dig("tags", "cpflow/app") == app && actual == expected
      raise "Inspect unverified or foreign lock for #{app}"
    end

    actual
  end

  def remove_app
    row = request(:get, gvc)
    return unless row
    raise "Unexpected rehearsal owner" unless row.dig("tags", "rehearsal") == app

    request(:delete, gvc)
    wait_for { request(:get, gvc).nil? }
  end

  def remove_fixture(dir)
    held = fixture_lock(dir)
    remove_app
    request(:delete, image_path) if request(:get, image_path)
    wait_for { request(:get, image_path).nil? }
    return unless held

    raise "Changed lock for #{app}" unless fixture_lock(dir) == held

    request(:delete, mutex)
    wait_for { request(:get, mutex).nil? }
  end

  it "recovers an age stop and verifies the pushed revision with the real runners" do
    target = "spec/review_cleanup_live_spec.rb"
    skip "Use RSpec Specific with this file alone" unless ENV.fetch("RSPEC_SPEC_PATHS", "") == target
    raise "Expected an explicit dispatch" unless ENV.fetch("GITHUB_EVENT_NAME") == "workflow_dispatch"
    raise "Use the default API" if ENV.key?("CPLN_ENDPOINT")
    raise "Invalid test org" unless org.match?(Config::CONTROL_PLANE_RESOURCE_NAME_REGEX)
    raise "Unexpected revision" unless ENV.fetch("GITHUB_SHA") == `git rev-parse HEAD`.strip
    raise "Expected an isolated destination" if [gvc, image_path, mutex].any? { |path| request(:get, path) }

    Dir.mktmpdir do |dir|
      build_image
      verify_app(dir, "check") { create_app }
      cleanup_stale_apps(dir)
      row = request(:get, "#{gvc}/workload/web")
      expect(row.dig("spec", "defaultOptions", "suspend")).to be(true)
      expect(row.dig("tags", "cpflow/age-stop")).to eq("#{row.fetch('id')}:#{row.fetch('version')}")
      verify_app(dir, "resume")
    ensure
      remove_fixture(dir)
    end
  end
end
