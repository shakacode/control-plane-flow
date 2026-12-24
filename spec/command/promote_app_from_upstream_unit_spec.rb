# frozen_string_literal: true

require "spec_helper"

describe Command::PromoteAppFromUpstream do
  # Runs the nested commands through the real CLI; only Control Plane and Docker are faked.
  describe "promoting while another image is pushed to the app" do
    let(:org) { "test-org" }
    let(:images) { ["#{app}:5"] }
    let(:deployed_images) { [] }
    let(:cp) do
      instance_double(
        Controlplane,
        profile_exists?: false,
        profile_create: true,
        profile_switch: true,
        profile_delete: true,
        extract_image_commit: "abc123",
        image_login: true,
        image_pull: true,
        image_tag: true,
        fetch_image_details: { "digest" => "sha256:#{'a' * 64}" },
        fetch_workload!: {
          "name" => "rails",
          "spec" => { "containers" => [{ "name" => "rails", "image" => "/org/#{org}/image/#{app}:5" }] }
        },
        fetch_workload_deployments: {}
      )
    end

    before do
      stub_env("CPLN_ORG", org)
      stub_env("CPLN_UPSTREAM", "upstream-app")
      stub_env("CPLN_ORG_UPSTREAM", "upstream-org")
      allow(Controlplane).to receive(:new).and_return(cp)
      allow(Shell).to receive(:cmd).with("docker", "version", capture_stderr: true).and_return({ success: true })
      allow(cp).to receive(:latest_image) { |name = app, *| name == app ? images.last : "#{name}:9_abc123" }
      allow(cp).to receive(:latest_image_next).with(app, org, commit: "abc123").and_return("#{app}:6_abc123")
      allow(cp).to receive(:image_push).with("#{org}.registry.cpln.io/#{app}:6_abc123") do
        images.push("#{app}:6_abc123", "#{app}:7")
        true
      end
      allow(cp).to receive(:workload_set_image_ref) do |_workload, image:, **|
        deployed_images << image
        { success: true, output: "" }
      end
    end

    context "without a release script" do
      let(:app) { dummy_test_app("nothing") }

      it "deploys the copied image instead of the newer one" do
        result = run_cpflow_command("promote-app-from-upstream", "-a", app, "-t", "token")

        expect(result[:status]).to eq(0), result[:stderr]
        expect(images.last).to eq("#{app}:7")
        expect(deployed_images).to eq(["#{app}:6_abc123"])
      end

      it "adds the copied image's digest when digest mode is enabled" do
        result = run_cpflow_command("promote-app-from-upstream", "-a", app, "-t", "token", "--use-digest-image-ref")

        expect(result[:status]).to eq(0), result[:stderr]
        expect(cp).to have_received(:fetch_image_details).with("#{app}:6_abc123")
        expect(deployed_images).to eq(["#{app}:6_abc123@sha256:#{'a' * 64}"])
      end

      it "deploys nothing when the copied image is unknown" do
        allow(cp).to receive_messages(latest_image_next: nil, image_push: true)

        result = run_cpflow_command("promote-app-from-upstream", "-a", app, "-t", "token")

        expect(result[:status]).to eq(ExitCode::ERROR_DEFAULT)
        expect(result[:stderr]).to include("Can't determine which image was copied from upstream")
        expect(deployed_images).to be_empty
      end
    end

    context "with a release script" do
      let(:app) { dummy_test_app }

      it "runs the release script in the copied image" do
        release_images = []
        allow(Command::Run).to receive(:new) do |config|
          release_images << config.options[:image]
          instance_double(Command::Run, call: nil)
        end

        result = run_cpflow_command("promote-app-from-upstream", "-a", app, "-t", "token")

        expect(result[:status]).to eq(0), result[:stderr]
        expect(release_images).to eq(["#{app}:6_abc123"])
        expect(deployed_images).to eq(["#{app}:6_abc123"])
      end
    end
  end

  describe "#deploy_image" do
    let(:command) { described_class.new(config) }
    let(:config) do
      instance_double(
        Config,
        app: "test-app",
        current: current,
        options: options,
        use_digest_image_ref?: use_digest_image_ref
      )
    end
    let(:current) { {} }
    let(:options) { {} }
    let(:use_digest_image_ref) { false }

    before do
      allow(command).to receive(:run_cpflow_command)
    end

    it "omits digest flags when digest mode is unset" do
      command.send(:deploy_image, "test-app:6")

      expect(command).to have_received(:run_cpflow_command).with("deploy-image", "-a", "test-app", "--image",
                                                                 "test-app:6")
    end

    context "when digest mode is explicitly disabled" do
      let(:options) { { use_digest_image_ref: false } }

      it "forwards the explicit disable flag" do
        command.send(:deploy_image, "test-app:6")

        expect(command)
          .to have_received(:run_cpflow_command)
          .with("deploy-image", "-a", "test-app", "--image", "test-app:6", "--no-use-digest-image-ref")
      end
    end

    context "when digest mode resolves to true" do
      let(:use_digest_image_ref) { true }

      it "forwards the enable flag" do
        command.send(:deploy_image, "test-app:6")

        expect(command)
          .to have_received(:run_cpflow_command)
          .with("deploy-image", "-a", "test-app", "--image", "test-app:6", "--use-digest-image-ref")
      end
    end

    context "when the current app config has a release script" do
      let(:current) { { release_script: "release.sh" } }

      it "forwards the release phase flag" do
        command.send(:deploy_image, "test-app:6")

        expect(command)
          .to have_received(:run_cpflow_command)
          .with("deploy-image", "-a", "test-app", "--image", "test-app:6", "--run-release-phase")
      end
    end

    context "when the current app config has a release script and digest mode resolves to true" do
      let(:current) { { release_script: "release.sh" } }
      let(:use_digest_image_ref) { true }

      it "forwards the release phase and digest flags" do
        command.send(:deploy_image, "test-app:6")

        expect(command)
          .to have_received(:run_cpflow_command)
          .with(
            "deploy-image",
            "-a",
            "test-app",
            "--image",
            "test-app:6",
            "--run-release-phase",
            "--use-digest-image-ref"
          )
      end
    end

    context "when the current app config is missing" do
      let(:current) { nil }

      it "still invokes deploy-image without release phase" do
        command.send(:deploy_image, "test-app:6")

        expect(command).to have_received(:run_cpflow_command).with("deploy-image", "-a", "test-app", "--image",
                                                                   "test-app:6")
      end
    end
  end
end
