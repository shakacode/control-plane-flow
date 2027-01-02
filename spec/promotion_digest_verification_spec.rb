# frozen_string_literal: true

require "spec_helper"
require "json"
require "open3"
require "tmpdir"
require "yaml"

describe "Staging promotion digest verification", :aggregate_failures do # rubocop:disable RSpec/DescribeClass
  let(:sha) { "a" * 40 }
  let(:preview_digest) { "sha256:#{'b' * 64}" }
  let(:overwritten_digest) { "sha256:#{'e' * 64}" }
  let(:tag) { "app:main_#{sha}" }
  let(:pinned_image) { "#{tag}@#{preview_digest}" }

  def preview_script
    File.read(".github/actions/cpflow-preview-promotion/preview-promotion.sh")
  end

  def workflow_step(path, id)
    YAML.safe_load_file(path, aliases: true)
        .dig("jobs", "promote-to-production", "steps")
        .find { |step| step["id"] == id }
  end

  def parse_github_output(path)
    return {} unless File.exist?(path)

    File.readlines(path, chomp: true).each_with_object({}) do |line, hash|
      key, value = line.split("=", 2)
      hash[key] = value
    end
  end

  def write_stub_cpln(dir, image_get_script:)
    script = <<~BASH
      #!/bin/bash
      set -euo pipefail
      case "$1 $2" in
        "workload get") printf '%s\n' "$TEST_WORKLOAD" ;;
        "image get") #{image_get_script} ;;
        "image query") printf '{"items":[]}\n' ;;
        *) echo "unexpected cpln call: $*" >&2; exit 2 ;;
      esac
    BASH
    File.write(File.join(dir, "cpln"), script, mode: "w", perm: 0o755)
  end

  def write_stub_gh_and_timeout(dir)
    File.write(File.join(dir, "gh"), "#!/bin/sh\nprintf '[]'\n", mode: "w", perm: 0o755)
    File.write(File.join(dir, "timeout"), "#!/bin/sh\nshift\nexec \"$@\"\n", mode: "w", perm: 0o755)
  end

  def run_preview(workload_image:, image_get_script:)
    Dir.mktmpdir do |dir|
      write_stub_cpln(dir, image_get_script: image_get_script)
      write_stub_gh_and_timeout(dir)
      output_path = File.join(dir, "output")
      stdout, stderr, status = Open3.capture3(preview_env(dir, workload_image, output_path),
                                              "bash", stdin_data: preview_script)
      [parse_github_output(output_path), stdout, stderr, status]
    end
  end

  def preview_env(dir, workload_image, output_path)
    {
      "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "BASH_ENV" => "/dev/null",
      "CPLN_TOKEN" => "test-staging-token", "CPLN_ORG_STAGING" => "stage",
      "STAGING_APP_NAME" => "app-stage", "PRIMARY_WORKLOAD" => "rails",
      "TEST_WORKLOAD" => JSON.generate(spec: { containers: [{ image: workload_image }] }),
      "GH_TOKEN" => "fixture-token", "GH_REPO" => "example/app", "GITHUB_SERVER_URL" => "https://github.com",
      "GITHUB_STEP_SUMMARY" => File.join(dir, "summary"), "GITHUB_OUTPUT" => output_path
    }
  end

  def run_verify(workflow_path:, preview_image:, current_image:, image_get_script:, **env_overrides)
    Dir.mktmpdir do |dir|
      write_stub_cpln(dir, image_get_script: image_get_script)
      output_path = File.join(dir, "output")
      env = verify_env(dir, preview_image, current_image, output_path).merge(env_overrides)
      script = workflow_step(workflow_path, "verify-preview").fetch("run")
      stdout, stderr, status = Open3.capture3(env, "bash", stdin_data: script)
      [parse_github_output(output_path), stdout, stderr, status]
    end
  end

  def verify_env(dir, preview_image, current_image, output_path)
    {
      "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "BASH_ENV" => "/dev/null",
      "PREVIEW_WORKLOAD" => "rails", "CURRENT_PRIMARY_WORKLOAD" => "rails",
      "PREVIEW_IMAGE" => preview_image, "CURRENT_STAGING_IMAGE" => current_image,
      "PREVIEW_PRODUCTION_COMMIT" => sha, "CURRENT_PRODUCTION_IMAGE" => "app:v1_#{sha}",
      "PRE_DEPLOY_HOOK_PRESENT" => "false", "POST_DEPLOY_HOOK_PRESENT" => "false",
      "CPLN_TOKEN_STAGING" => "test-staging-token", "CPLN_ORG_STAGING" => "stage", "GITHUB_OUTPUT" => output_path
    }
  end

  def run_copy_image(workflow_path:, staging_image:, expected_source:)
    Dir.mktmpdir do |dir|
      write_stub_cpln(dir, image_get_script: "exit 99")
      write_stub_docker(dir)
      output_path = File.join(dir, "output")
      env = copy_env(dir, staging_image, expected_source, output_path)
      stdout, stderr, status = Open3.capture3(env, "bash",
                                              stdin_data: workflow_step(workflow_path, "copy-image").fetch("run"))
      [parse_github_output(output_path), stdout, stderr, status]
    end
  end

  def write_stub_docker(dir)
    script = <<~BASH
      #!/bin/bash
      set -euo pipefail
      if [[ "$1" == login ]]; then cat > /dev/null; exit 0; fi
      test "$1 $2" = "buildx imagetools"
      case "$3" in
        inspect|create) [[ "${!#}" == "$EXPECTED_SOURCE" ]] ;;
        *) exit 2 ;;
      esac
    BASH
    File.write(File.join(dir, "docker"), script, mode: "w", perm: 0o755)
  end

  def copy_env(dir, staging_image, expected_source, output_path)
    {
      "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "BASH_ENV" => "/dev/null",
      "CPLN_ORG_STAGING" => "stage", "CPLN_ORG_PRODUCTION" => "production", "PRODUCTION_APP_NAME" => "app",
      "CPLN_TOKEN_STAGING" => "test-staging-token", "CPLN_TOKEN_PRODUCTION" => "test-prod-token",
      "COPY_IMAGE_RETRIES" => "0", "COPY_IMAGE_RETRY_INTERVAL" => "0", "GITHUB_OUTPUT" => output_path,
      "STAGING_IMAGE" => staging_image, "EXPECTED_SOURCE" => expected_source
    }
  end

  describe "preview-promotion.sh" do
    it "pins a tag-only staging image to its current digest before approval" do
      image_get = <<~BASH
        test "$*" = "image get #{tag} --org stage -o json"
        test "$CPLN_TOKEN" = "test-staging-token"
        printf '%s\n' '{"digest":"#{preview_digest}"}'
      BASH

      [tag, "/org/stage/image/#{tag}", "stage.registry.cpln.io/#{tag}"].each do |raw_ref|
        outputs, _stdout, stderr, status = run_preview(workload_image: raw_ref, image_get_script: image_get)
        expect(status).to be_success, stderr
        expect(outputs["staging_image"]).to eq(pinned_image)
      end
    end

    it "keeps an already digest-pinned staging image without querying cpln image get" do
      outputs, _stdout, stderr, status = run_preview(
        workload_image: "stage.registry.cpln.io/#{pinned_image}",
        image_get_script: "exit 99"
      )

      expect(status).to be_success, stderr
      expect(outputs["staging_image"]).to eq(pinned_image)
    end

    it "fails preview when a tag-only staging image digest cannot be read or is malformed" do
      [
        "exit 1",
        "printf '{}'",
        "printf '{\"digest\":\"sha256:short\"}'",
        "printf '{\"digest\":\"sha256:#{'B' * 64}\"}\n'"
      ].each do |bad_lookup|
        outputs, stdout, _stderr, status = run_preview(workload_image: tag, image_get_script: bad_lookup)
        expect(status).not_to be_success
        expect(stdout).to include("Could not read the digest of staging image '#{tag}'")
        expect(outputs).not_to have_key("staging_image")
      end
    end

    it "fails preview when a workload image carries an invalid digest" do
      ["#{tag}@sha256:bad", "#{tag}@", "#{pinned_image}@#{preview_digest}"].each do |bad_ref|
        outputs, stdout, _stderr, status = run_preview(workload_image: bad_ref, image_get_script: "exit 99")
        expect(status).not_to be_success
        expect(stdout).to include("invalid digest")
        expect(outputs).not_to have_key("staging_image")
      end
    end
  end

  describe "workflow approval verification across both workflow copies" do
    it "uses identical verify-preview step definitions in both workflow copies" do
      paths = [
        ".github/workflows/cpflow-promote-staging-to-production.yml",
        "lib/github_flow_templates/.github/workflows/cpflow-promote-staging-to-production.yml"
      ]
      steps = paths.map { |path| workflow_step(path, "verify-preview").values_at("env", "run") }
      expect(steps.last).to eq(steps.first)
    end

    {
      "reusable" => ".github/workflows/cpflow-promote-staging-to-production.yml",
      "generated" => "lib/github_flow_templates/.github/workflows/cpflow-promote-staging-to-production.yml"
    }.each do |kind, workflow_path|
      context "with the #{kind} workflow" do
        it "stops promotion when a tag-only staging image is overwritten between preview and approval" do
          preview_outputs, _stdout, stderr, preview_status = run_preview(
            workload_image: tag,
            image_get_script: "printf '{\"digest\":\"#{preview_digest}\"}\n'"
          )
          expect(preview_status).to be_success, stderr

          outputs, stdout, _stderr, status = run_verify(
            workflow_path: workflow_path,
            preview_image: preview_outputs.fetch("staging_image"),
            current_image: tag,
            image_get_script: "printf '{\"digest\":\"#{overwritten_digest}\"}\n'"
          )

          expect(status).not_to be_success
          expect(stdout).to include("Staging changed since the preview", preview_digest, overwritten_digest)
          expect(outputs).not_to have_key("pinned_staging_image")
        end

        it "pins and copies the preview digest when a tag-only staging image keeps the same digest" do
          image_get = <<~BASH
            test "$*" = "image get #{tag} --org stage -o json"
            test "$CPLN_TOKEN" = "test-staging-token"
            printf '%s\n' '{"digest":"#{preview_digest}"}'
          BASH
          preview_outputs, _stdout, stderr, preview_status = run_preview(
            workload_image: tag,
            image_get_script: image_get
          )
          expect(preview_status).to be_success, stderr

          verify_outputs, _stdout, stderr, verify_status = run_verify(
            workflow_path: workflow_path,
            preview_image: preview_outputs.fetch("staging_image"),
            current_image: tag,
            image_get_script: image_get
          )
          expect(verify_status).to be_success, stderr
          expect(verify_outputs["pinned_staging_image"]).to eq(pinned_image)

          copy_outputs, _stdout, stderr, copy_status = run_copy_image(
            workflow_path: workflow_path,
            staging_image: verify_outputs.fetch("pinned_staging_image"),
            expected_source: "stage.registry.cpln.io/app@#{preview_digest}"
          )
          expect(copy_status).to be_success, stderr
          expect(copy_outputs["pinned_image"]).to eq("app:1_#{sha}@#{preview_digest}")
        end

        it "keeps already digest-pinned staging workloads working without calling cpln image get" do
          outputs, _stdout, stderr, status = run_verify(
            workflow_path: workflow_path,
            preview_image: pinned_image,
            current_image: pinned_image,
            image_get_script: "exit 99"
          )

          expect(status).to be_success, stderr
          expect(outputs["pinned_staging_image"]).to eq(pinned_image)
        end

        it "stops when a digest-pinned staging workload changes digest during approval" do
          outputs, stdout, _stderr, status = run_verify(
            workflow_path: workflow_path,
            preview_image: pinned_image,
            current_image: "#{tag}@#{overwritten_digest}",
            image_get_script: "exit 99"
          )

          expect(status).not_to be_success
          expect(stdout).to include("Staging changed since the preview")
          expect(outputs).not_to have_key("pinned_staging_image")
        end

        it "stops when a tag-only staging image changes tag before calling cpln image get" do
          outputs, stdout, _stderr, status = run_verify(
            workflow_path: workflow_path,
            preview_image: pinned_image,
            current_image: "app:main_#{'f' * 40}",
            image_get_script: "exit 99"
          )

          expect(status).not_to be_success
          expect(stdout).to include("Staging changed since the preview")
          expect(outputs).not_to have_key("pinned_staging_image")
        end

        it "stops when a tag-only staging image digest lookup fails after approval" do
          outputs, stdout, _stderr, status = run_verify(
            workflow_path: workflow_path,
            preview_image: pinned_image,
            current_image: tag,
            image_get_script: "exit 1"
          )

          expect(status).not_to be_success
          expect(stdout).to include("Could not read the digest of staging image '#{tag}'")
          expect(outputs).not_to have_key("pinned_staging_image")
        end

        it "rejects an unpinned or malformed preview staging image before calling cpln image get" do
          [tag, "#{tag}@sha256:bad", "@#{preview_digest}", "#{tag}\nextra=1@#{preview_digest}"].each do |bad_preview|
            outputs, stdout, _stderr, status = run_verify(
              workflow_path: workflow_path,
              preview_image: bad_preview,
              current_image: tag,
              image_get_script: "exit 99"
            )

            expect(status).not_to be_success
            expect(stdout).to include("not pinned to a digest")
            expect(outputs).not_to have_key("pinned_staging_image")
          end
        end
      end
    end
  end
end
