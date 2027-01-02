# frozen_string_literal: true

require "spec_helper"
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
            "GITHUB_OUTPUT" => "/dev/null", "POST_DEPLOY_HOOK_PRESENT" => "false" }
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

  it "pins a tag-only staging image, with or without a pre-deploy hook" do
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
      cpflow = File.join(directory, "cpflow")
      File.write(cpflow, "#!/bin/bash\nexit 0\n", mode: "w", perm: 0o755)
      output = File.join(directory, "github-output")
      extra_env = {
        "PATH" => "#{directory}:#{ENV.fetch('PATH')}", "GITHUB_OUTPUT" => output,
        "PRE_DEPLOY_HOOK_PRESENT" => "true", "CPLN_TOKEN_STAGING" => "test-staging-token",
        "CPLN_ORG_STAGING" => "staging"
      }

      _, stderr, status = verify_snapshot(preview_image: image, current_image: tag, baseline: sha,
                                          production_image: "app:v1_#{sha}", **extra_env)

      expect(status).to be_success, stderr
      expect(File.readlines(output, chomp: true)).to contain_exactly(
        "pinned_staging_image=#{image}", "post_deploy_hook_present=false",
        "rollback_cpln=#{cpln}", "promotion_cpflow=#{cpflow}"
      )

      File.delete(output)
      without_hook = extra_env.merge("PRE_DEPLOY_HOOK_PRESENT" => "false")
      _, stderr, status = verify_snapshot(preview_image: image, current_image: tag, baseline: sha,
                                          production_image: "app:v1_#{sha}", **without_hook)
      expect(status).to be_success, stderr
      expect(File.readlines(output, chomp: true)).to include("pinned_staging_image=#{image}")

      stdout, _, status = verify_snapshot(preview_image: image, current_image: tag, baseline: sha,
                                          production_image: "app:v1_#{sha}",
                                          **without_hook, "CPLN_TOKEN_STAGING" => "rejected")
      expect(status).not_to be_success
      expect(stdout).to include("Could not read the digest of staging image '#{tag}'")
    end
  end

  it "stops before the image copy if the pre-deploy hook changed a promotion input" do
    Dir.mktmpdir do |directory|
      config_path = File.join(directory, ".controlplane/controlplane.yml")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, "apps: {}\n")
      helper = File.join(directory, "check-production.sh")
      File.write(helper, "exit 1\n")
      manifest = File.join(directory, ".github/cpflow-hooks/promote-post-deploy/action.yml")
      FileUtils.mkdir_p(File.dirname(manifest))
      File.write(manifest, "runs: {using: composite, steps: [{shell: bash, run: bash check-production.sh}]}\n")
      File.write(File.join(directory, ".gitignore"), "generated-check.sh\n")
      git = %w[git -C] + [directory]
      expect(system(*git, "init", "-q")).to be true
      expect(system(*git, "add", ".")).to be true
      expect(system(*git, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.test",
                    "-c", "commit.gpgsign=false", "commit", "-qm", "Approved checkout")).to be true
      approved_checkout = Open3.capture2(*git, "rev-parse", "HEAD").first.strip
      support_checkout = File.join(directory, ".cpflow")
      FileUtils.mkdir_p(support_checkout)
      cpln = File.join(support_checkout, "cpln")
      File.write(cpln, <<~'BASH')
        #!/bin/bash
        set -e
        test "$*" = "workload get rails --gvc app --org production -o json"
        printf '%s\n' "$LIVE_WORKLOAD"
      BASH
      File.chmod(0o755, cpln)
      cpflow = File.join(support_checkout, "cpflow")
      File.write(cpflow, "#!/bin/bash\nexit 0\n", mode: "w", perm: 0o755)
      support_git = %w[git -C] + [support_checkout]
      expect(system(*support_git, "init", "-q")).to be true
      expect(system(*support_git, "add", ".")).to be true
      expect(system(*support_git, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.test",
                    "-c", "commit.gpgsign=false", "commit", "-qm", "Support checkout")).to be true
      support_commit = Open3.capture2(*support_git, "rev-parse", "HEAD").first.strip
      containers = [{ name: "rails", image: "app:1" }, { name: "sidecar", image: "app:1" }]
      env = {
        "PATH" => "#{support_checkout}:#{ENV.fetch('PATH')}",
        "BASH_ENV" => "/dev/null", "PRODUCTION_APP_NAME" => "app", "CPLN_ORG_PRODUCTION" => "production",
        "CONFIG_FILE_PATH" => nil, "APPROVED_CHECKOUT" => approved_checkout, "SUPPORT_CHECKOUT" => support_commit,
        "PROMOTION_CPLN" => cpln, "PROMOTION_CPFLOW" => cpflow,
        "ROLLBACK_STATE" => JSON.generate(rails: { containers: containers }),
        "LIVE_WORKLOAD" => JSON.generate(spec: { containers: containers })
      }
      script = promotion_step("verify-production-after-hook").fetch("run")
      _, stderr, status = Open3.capture3(env, "bash", stdin_data: script, chdir: directory)
      expect(status).to be_success, stderr

      Dir.mktmpdir do |hook_bin|
        hook_env = env.merge("PATH" => "#{hook_bin}:#{env.fetch('PATH')}")
        File.write(File.join(hook_bin, "other-tool"), "#!/bin/bash\nexit 0\n", mode: "w", perm: 0o755)
        _, stderr, status = Open3.capture3(hook_env, "bash", stdin_data: script, chdir: directory)
        expect(status).to be_success, stderr

        %w[cpln cpflow].each do |name|
          shadow = File.join(hook_bin, name)
          File.write(shadow, "#!/bin/bash\nexit 97\n", mode: "w", perm: 0o755)
          stdout, _, status = Open3.capture3(hook_env, "bash", stdin_data: script, chdir: directory)
          expect(status).not_to be_success
          expect(stdout).to include("The pre-deploy hook changed the Control Plane CLI or cpflow executable.")
          File.delete(shadow)
        end
      end

      changed_files = [config_path, helper, manifest, "untracked", "generated-check.sh"]
      changed_files.each do |path|
        path = File.expand_path(path, directory)
        original = File.exist?(path) ? File.read(path) : nil
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "exit 0\n")
        stdout, _, status = Open3.capture3(env, "bash", stdin_data: script, chdir: directory)
        expect(status).not_to be_success
        expect(stdout).to include("The pre-deploy hook changed the app checkout.")
        original ? File.write(path, original) : File.delete(path)
      end

      stdout, _, status = Open3.capture3(env.merge("APPROVED_CHECKOUT" => sha), "bash",
                                         stdin_data: script, chdir: directory)
      expect(status).not_to be_success
      expect(stdout).to include("The pre-deploy hook changed the app checkout.")

      stdout, _, status = Open3.capture3(env.merge("CONFIG_FILE_PATH" => "other.yml"), "bash",
                                         stdin_data: script, chdir: directory)
      expect(status).not_to be_success
      expect(stdout).to include("The pre-deploy hook set CONFIG_FILE_PATH.")

      original_workload = env.fetch("LIVE_WORKLOAD")
      env["LIVE_WORKLOAD"] = JSON.generate(spec: { containers: containers.reverse })
      stdout, _, status = Open3.capture3(env, "bash", stdin_data: script, chdir: directory)
      expect(status).not_to be_success
      expect(stdout).to include("Production workload 'rails' changed during the pre-deploy hook")

      containers.last[:image] = "sidecar:2"
      env["LIVE_WORKLOAD"] = JSON.generate(spec: { containers: containers })
      stdout, _, status = Open3.capture3(env, "bash", stdin_data: script, chdir: directory)
      expect(status).not_to be_success
      expect(stdout).to include("Production workload 'rails' changed during the pre-deploy hook")

      FileUtils.remove_entry(File.join(support_checkout, ".git"))
      env["LIVE_WORKLOAD"] = original_workload
      stdout, _, status = Open3.capture3(env, "bash", stdin_data: script, chdir: directory)
      expect(status).not_to be_success
      expect(stdout).to include("The pre-deploy hook changed the cpflow support checkout.")
    end
  end

  it "copies the staged digest even when its original tag is gone" do
    Dir.mktmpdir do |directory|
      File.write(File.join(directory, "cpln"), <<~BASH, mode: "w", perm: 0o755)
        #!/bin/bash
        case "$1 $2" in
          "image get") exit 1 ;;
          "image query") echo '{"items":[]}' ;;
          *) exit 2 ;;
        esac
      BASH
      File.write(File.join(directory, "docker"), <<~BASH, mode: "w", perm: 0o755)
        #!/bin/bash
        set -euo pipefail
        if [[ "$1" == login ]]; then
          cat > /dev/null
          exit 0
        fi
        test "$1 $2" = "buildx imagetools"
        test "${!#}" = "$EXPECTED_SOURCE"
        case "$3" in
          inspect) test "$DIGEST_AVAILABLE" = true ;;
          create) touch "$COPY_MARKER" ;;
          *) exit 2 ;;
        esac
      BASH
      output = File.join(directory, "output")
      marker = File.join(directory, "copied")
      env = {
        "PATH" => "#{directory}:#{ENV.fetch('PATH')}", "BASH_ENV" => "/dev/null",
        "CPLN_ORG_STAGING" => "staging", "CPLN_ORG_PRODUCTION" => "production", "PRODUCTION_APP_NAME" => "app",
        "CPLN_TOKEN_STAGING" => "fixture-staging", "CPLN_TOKEN_PRODUCTION" => "fixture-production",
        "COPY_IMAGE_RETRIES" => "0", "COPY_IMAGE_RETRY_INTERVAL" => "0", "GITHUB_OUTPUT" => output,
        "STAGING_IMAGE" => image, "EXPECTED_SOURCE" => "staging.registry.cpln.io/app@#{image.split('@').last}",
        "DIGEST_AVAILABLE" => "true", "COPY_MARKER" => marker
      }
      script = promotion_step("copy-image").fetch("run")
      _, stderr, status = Open3.capture3(env, "bash", stdin_data: script)
      expect(status).to be_success, stderr
      expect(File.readlines(output, chomp: true)).to contain_exactly(
        "image=app:1_#{sha}", "pinned_image=app:1_#{sha}@#{image.split('@').last}", "staging_commit=#{sha}"
      )
      expect(File).to exist(marker)
      FileUtils.rm_f(marker)

      stdout, _, status = Open3.capture3(env.merge("DIGEST_AVAILABLE" => "false"), "bash", stdin_data: script)
      expect(status).not_to be_success
      expect(stdout).to include("Could not copy staging image")
      expect(File).not_to exist(marker)

      tag_env = env.merge("STAGING_IMAGE" => image.split("@").first)
      stdout, _, status = Open3.capture3(tag_env, "bash", stdin_data: script)
      expect(status).not_to be_success
      expect(stdout).to include("is not pinned to a digest")
      expect(File).not_to exist(marker)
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
        "PRODUCTION_IMAGE" => "app:2",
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
        "PRIMARY_WORKLOAD" => "rails", "PRODUCTION_IMAGE" => "app:2@sha256:#{'a' * 64}"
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

      overwritten = [{ image: "/org/production/image/app:2@sha256:#{'b' * 64}" }]
      env["LIVE_WORKLOAD"] = JSON.generate(spec: { containers: overwritten }, status: ready)
      stdout, _, status = Open3.capture3(env, "bash", stdin_data: script)
      expect(status).not_to be_success
      expect(stdout).to include("is not using the promoted image")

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
