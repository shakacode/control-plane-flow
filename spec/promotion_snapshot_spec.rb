# frozen_string_literal: true

require "spec_helper"
require "digest"
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "yaml"

describe "Approved promotion snapshot", :aggregate_failures do # rubocop:disable RSpec/DescribeClass
  let(:sha) { "a" * 40 }
  let(:image) { "app:main_#{sha}@sha256:#{'b' * 64}" }

  def promotion_step(id)
    workflow = YAML.load_file(".github/workflows/cpflow-promote-staging-to-production.yml")
    workflow.dig("jobs", "promote-to-production", "steps").find { |item| item["id"] == id }
  end

  def verify_snapshot(preview_image:, current_image:, baseline:, production_image:, **env_overrides)
    step = promotion_step("verify-preview")
    env = { "PREVIEW_IMAGE" => preview_image, "CURRENT_STAGING_IMAGE" => current_image,
            "PREVIEW_PRODUCTION_COMMIT" => baseline, "CURRENT_PRODUCTION_IMAGE" => production_image,
            "PREVIEW_WORKLOAD" => "rails", "CURRENT_PRIMARY_WORKLOAD" => "rails", "BASH_ENV" => "/dev/null",
            "GITHUB_OUTPUT" => "/dev/null", "POST_DEPLOY_HOOK_HASHES" => ":" }
    Open3.capture3(env.merge(env_overrides), "bash", stdin_data: step.fetch("run"))
  end

  it "allows the exact staging image and recorded production commit" do
    _, _, status = verify_snapshot(preview_image: image, current_image: image, baseline: sha,
                                   production_image: "/org/prod/image/app:v1_#{sha}@sha256:#{'c' * 64}")
    expect(status).to be_success
  end

  it "stops when staging changes while approval is pending" do
    stdout, _, status = verify_snapshot(preview_image: image, current_image: "app:main_#{'d' * 40}",
                                        baseline: sha, production_image: "app:v1_#{sha}")
    expect(status).not_to be_success
    expect(stdout).to include("Staging changed since the preview")
  end

  it "pins a tag-only staging image before running a pre-deploy hook" do
    Dir.mktmpdir do |directory|
      cpln = File.join(directory, "cpln")
      tag, digest = image.split("@")
      File.write(cpln, <<~BASH)
        #!/bin/bash
        set -e
        test "$*" = "image get #{tag} --org staging -o json"
        test "$CPLN_TOKEN" = test-staging-token
        printf '%s\n' '{"digest":"#{digest}"}'
      BASH
      File.chmod(0o755, cpln)
      output = File.join(directory, "github-output")
      extra_env = {
        "PATH" => "#{directory}:#{ENV.fetch('PATH')}", "GITHUB_OUTPUT" => output,
        "PRE_DEPLOY_HOOK_PRESENT" => "true", "CPLN_TOKEN_STAGING" => "test-staging-token",
        "CPLN_ORG_STAGING" => "staging"
      }

      _, stderr, status = verify_snapshot(preview_image: tag, current_image: tag, baseline: sha,
                                          production_image: "app:v1_#{sha}", **extra_env)

      expect(status).to be_success, stderr
      expect(File.readlines(output, chomp: true)).to contain_exactly(
        "pinned_staging_image=#{image}", "post_deploy_hook_hashes=:"
      )
    end
  end

  it "stops before the image copy if the pre-deploy hook changed a promotion input" do
    Dir.mktmpdir do |directory|
      config_path = File.join(directory, ".controlplane/controlplane.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, "apps: {}\n")
      cpln = File.join(directory, "cpln")
      File.write(cpln, <<~'BASH')
        #!/bin/bash
        set -e
        test "$*" = "workload get rails --gvc app --org production -o json"
        printf '%s\n' "$LIVE_WORKLOAD"
      BASH
      File.chmod(0o755, cpln)
      containers = [{ name: "rails", image: "app:1" }, { name: "sidecar", image: "app:1" }]
      env = {
        "PATH" => "#{directory}:#{ENV.fetch('PATH')}",
        "BASH_ENV" => "/dev/null", "PRODUCTION_APP_NAME" => "app", "CPLN_ORG_PRODUCTION" => "production",
        "CONFIG_FILE_PATH" => nil, "DEPLOY_CONFIG_SHA256" => Digest::SHA256.file(config_path).hexdigest,
        "APPROVED_POST_DEPLOY_HOOK_HASHES" => "abc:", "POST_DEPLOY_HOOK_HASHES" => "abc:",
        "ROLLBACK_STATE" => JSON.generate(rails: { containers: containers }),
        "LIVE_WORKLOAD" => JSON.generate(spec: { containers: containers })
      }
      script = promotion_step("verify-production-after-hook").fetch("run")
      _, stderr, status = Open3.capture3(env, "bash", stdin_data: script, chdir: directory)
      expect(status).to be_success, stderr

      [[":", "abc:"], ["abc:", ":"], ["abc:", "def:"], ["abc:", ":abc"]].each do |original, current|
        hook_env = { "APPROVED_POST_DEPLOY_HOOK_HASHES" => original, "POST_DEPLOY_HOOK_HASHES" => current }
        stdout, _, status = Open3.capture3(env.merge(hook_env), "bash", stdin_data: script, chdir: directory)
        expect(status).not_to be_success
        expect(stdout).to include("The pre-deploy hook changed the post-deploy hook manifest.")
      end

      env["LIVE_WORKLOAD"] = JSON.generate(spec: { containers: containers.reverse })
      stdout, _, status = Open3.capture3(env, "bash", stdin_data: script, chdir: directory)
      expect(status).not_to be_success
      expect(stdout).to include("Production workload 'rails' changed during the pre-deploy hook")

      containers.last[:image] = "sidecar:2"
      env["LIVE_WORKLOAD"] = JSON.generate(spec: { containers: containers })
      stdout, _, status = Open3.capture3(env, "bash", stdin_data: script, chdir: directory)
      expect(status).not_to be_success
      expect(stdout).to include("Production workload 'rails' changed during the pre-deploy hook")

      File.write(config_path, "apps: {app: {app_workloads: [rails, worker]}}\n")
      stdout, _, status = Open3.capture3(env, "bash", stdin_data: script, chdir: directory)
      expect(status).not_to be_success
      expect(stdout).to include("The pre-deploy hook changed the deployment configuration.")
    end
  end

  it "stops before post-deploy checks when cpflow did not start an image update" do
    Dir.mktmpdir do |directory|
      cpflow = File.join(directory, "cpflow")
      File.write(cpflow, <<~BASH)
        #!/bin/bash
        if [[ "$START_DEPLOYMENT" == "true" ]]; then
          touch "$CPFLOW_DEPLOYMENT_STARTED_FILE"
        fi
      BASH
      File.chmod(0o755, cpflow)
      output = File.join(directory, "github-output")
      env = {
        "PATH" => "#{directory}:#{ENV.fetch('PATH')}", "BASH_ENV" => "/dev/null", "GITHUB_OUTPUT" => output,
        "PRODUCTION_APP_NAME" => "app", "CPLN_ORG_PRODUCTION" => "production", "RELEASE_PHASE_FLAG" => "",
        "START_DEPLOYMENT" => "false", "POST_DEPLOY_HOOK_PRESENT" => "true"
      }
      script = promotion_step("deploy-production").fetch("run")
      stdout, _, status = Open3.capture3(env, "bash", stdin_data: script)
      expect(status).not_to be_success
      expect(stdout).to include("No production workload image update started")

      _, stderr, status = Open3.capture3(env.merge("POST_DEPLOY_HOOK_PRESENT" => "false"), "bash", stdin_data: script)
      expect(status).to be_success, stderr

      _, stderr, status = Open3.capture3(env.merge("START_DEPLOYMENT" => "true"), "bash", stdin_data: script)
      expect(status).to be_success, stderr
      expect(File.read(output)).to eq("deployment_started=true\n")
    end
  end

  it "checks that the healthy primary workload uses the promoted image before running a post-deploy hook" do
    Dir.mktmpdir do |directory|
      cpln = File.join(directory, "cpln")
      File.write(cpln, <<~BASH)
        #!/bin/bash
        set -e
        test "$*" = "workload get rails --gvc app --org production -o json"
        printf '%s\n' "$LIVE_WORKLOAD"
      BASH
      File.chmod(0o755, cpln)
      env = {
        "PATH" => "#{directory}:#{ENV.fetch('PATH')}", "BASH_ENV" => "/dev/null",
        "CPLN_ORG_PRODUCTION" => "production", "PRODUCTION_APP_NAME" => "app",
        "PRIMARY_WORKLOAD" => "rails", "PRODUCTION_IMAGE" => "app:2"
      }
      script = promotion_step("verify-post-deploy-image").fetch("run")
      ready = { ready: true, readyLatest: true }
      env["LIVE_WORKLOAD"] = JSON.generate(spec: { containers: [{ image: "old-primary:1" }] }, status: ready)
      stdout, _, status = Open3.capture3(env, "bash", stdin_data: script)
      expect(status).not_to be_success
      expect(stdout).to include("The primary production workload 'rails' is not using the promoted image")

      containers = [
        { image: "production.registry.cpln.io/app:older" }, { image: "/org/production/image/app:2@sha256:#{'a' * 64}" }
      ]
      env["LIVE_WORKLOAD"] = JSON.generate(spec: { containers: containers }, status: ready)
      _, stderr, status = Open3.capture3(env, "bash", stdin_data: script)
      expect(status).to be_success, stderr

      env["LIVE_WORKLOAD"] = JSON.generate(spec: { containers: containers }, status: ready.merge(readyLatest: false))
      stdout, _, status = Open3.capture3(env, "bash", stdin_data: script)
      expect(status).not_to be_success
      expect(stdout).to include("does not report its latest deployment ready")
    end
  end

  it "stops when the release record does not describe live production" do
    stdout, _, status = verify_snapshot(preview_image: image, current_image: image, baseline: sha,
                                        production_image: "app:v1_#{'d' * 40}")
    expect(status).not_to be_success
    expect(stdout).to include("Live production does not match")
  end

  it "stops when the production job selects a different primary workload" do
    stdout, _, status = verify_snapshot(preview_image: image, current_image: image, baseline: sha,
                                        production_image: "app:v1_#{sha}", "CURRENT_PRIMARY_WORKLOAD" => "worker")
    expect(status).not_to be_success
    expect(stdout).to include("production primary workload differs")
  end

  it "allows unavailable production provenance without claiming a comparison" do
    _, _, status = verify_snapshot(preview_image: image, current_image: image, baseline: "",
                                   production_image: "app:legacy")
    expect(status).to be_success
  end
end
