# frozen_string_literal: true

require "spec_helper"
require "open3"
require "tmpdir"
require "yaml"

describe "Approved promotion snapshot", :aggregate_failures do # rubocop:disable RSpec/DescribeClass
  let(:sha) { "a" * 40 }
  let(:image) { "app:main_#{sha}@sha256:#{'b' * 64}" }

  def verify_snapshot(preview_image:, current_image:, baseline:, production_image:, **env_overrides)
    workflow = YAML.load_file(".github/workflows/cpflow-promote-staging-to-production.yml")
    step = workflow.dig("jobs", "promote-to-production", "steps").find { |item| item["id"] == "verify-preview" }
    env = { "PREVIEW_IMAGE" => preview_image, "CURRENT_STAGING_IMAGE" => current_image,
            "PREVIEW_PRODUCTION_COMMIT" => baseline, "CURRENT_PRODUCTION_IMAGE" => production_image,
            "PREVIEW_WORKLOAD" => "rails", "CURRENT_PRIMARY_WORKLOAD" => "rails", "BASH_ENV" => "/dev/null" }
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
      expect(File.read(output)).to eq("pinned_staging_image=#{image}\n")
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
