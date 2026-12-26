# frozen_string_literal: true

require "spec_helper"

# rubocop:disable RSpec/MultipleMemoizedHelpers
describe Command::ApplyTemplate do
  describe "#call" do
    let(:options) { { yes: true, preserve_existing_runtime: true } }
    let(:config) do
      instance_double(
        Config,
        args: %w[postgres rails worker],
        options: options,
        app: "test-review-123",
        org: "test-org",
        identity: "test-review-123-identity",
        current: { app_workloads: app_workloads }
      )
    end
    let(:app_workloads) { %w[rails worker] }
    let(:cp) { instance_double(Controlplane) }
    let(:parser) { instance_double(TemplateParser) }
    let(:command) { described_class.new(config) }
    let(:latest_image) { "/org/test-org/image/test-review-123:9_bad" }
    let(:deployed_image) { "/org/test-org/image/test-review-123:8_good" }
    let(:templates) do
      [
        {
          "kind" => "secret",
          "name" => "test-review-123-pg",
          "type" => "dictionary",
          "data" => { "password" => "template-placeholder" }
        },
        workload_template("rails"),
        workload_template("worker")
      ]
    end
    let(:existing_rails) do
      {
        "kind" => "workload",
        "name" => "rails",
        "status" => { "readyLatest" => true },
        "spec" => {
          "containers" => [
            { "name" => "rails", "image" => deployed_image }
          ]
        }
      }
    end
    let(:existing_workloads) { [existing_rails].compact }
    let(:applied_templates) { [] }

    def workload_template(name)
      {
        "kind" => "workload",
        "name" => name,
        "spec" => {
          "containers" => [
            { "name" => name, "image" => latest_image }
          ]
        }
      }
    end

    before do
      allow(TemplateParser).to receive(:new).with(command).and_return(parser)
      allow(parser).to receive(:template_filename) { |name| "#{__dir__}/../spec_helper.rb##{name}" }
      allow(parser).to receive(:parse).and_return(templates)
      allow(File).to receive(:exist?).and_call_original
      allow(File).to receive(:exist?).with(match(/spec_helper\.rb#/)).and_return(true)
      allow(command).to receive(:cp).and_return(cp)
      allow(config).to receive(:[]).with(:app_workloads).and_return(app_workloads)
      allow(cp).to receive(:fetch_secret).with("test-review-123-pg").and_return({ "name" => "test-review-123-pg" })
      allow(cp).to receive_messages(
        fetch_workloads: { "items" => existing_workloads },
        fetch_workload: nil
      )
      allow(cp).to receive(:fetch_workload).with("rails").and_return(existing_rails)
      allow(cp).to receive(:apply_hash) do |template|
        applied_templates << Marshal.load(Marshal.dump(template))
        [{ kind: template.fetch("kind"), name: template.fetch("name") }]
      end
    end

    context "with a setup callback" do
      let(:options) { { yes: true, add_app_identity: true } }
      let(:templates) do
        [
          { "kind" => "gvc", "name" => config.app },
          workload_template("rails"),
          { "kind" => "identity", "name" => config.identity, "description" => "custom" },
          { "kind" => "policy", "name" => "access", "targetKind" => "secret" },
          { "kind" => "domain", "name" => "route" },
          workload_template("worker")
        ]
      end

      before { allow(cp).to receive(:fetch_gvc).and_return(nil) }

      it "grants access after custom identities and policies but before any workload" do
        command.call { applied_templates << { "kind" => "grant" } }

        expect(applied_templates.map do |item|
          item["kind"]
        end).to eq(%w[gvc identity policy grant workload domain workload])
        expect(applied_templates[1]["description"]).to eq("custom")
      end

      it "keeps resources referenced by the app identity ahead of that identity" do
        identity = templates.delete_at(2)
        templates.insert(1, { "kind" => "agent", "name" => "network" }, identity)

        command.call { applied_templates << { "kind" => "grant" } }

        kinds = applied_templates.map { |item| item["kind"] }
        expect(kinds).to eq(%w[gvc agent identity policy grant workload domain workload])
      end

      it "moves a late agent together with its dependent identity" do
        templates.insert(2, { "kind" => "agent", "name" => "network" })

        command.call { applied_templates << { "kind" => "grant" } }

        kinds = applied_templates.map { |item| item["kind"] }
        expect(kinds).to eq(%w[gvc agent identity policy grant workload domain workload])
      end

      it "stops before granting access or starting workloads when a prerequisite fails" do
        allow(cp).to receive(:apply_hash).with(hash_including("kind" => "policy")).and_return(nil)
        granted = false

        expect { command.call { granted = true } }.to raise_error(SystemExit)
        expect(granted).to be(false)
        expect(applied_templates.map { |item| item["kind"] }).to eq(%w[gvc identity])
      end

      it "does not start workloads if a grant fails" do
        expect { command.call { raise "grant failed" } }.to raise_error("grant failed")
        expect(applied_templates.map { |item| item["kind"] }).not_to include("workload")
      end
    end

    it "preserves deployed app images and existing secret resources" do
      command.call

      expect(applied_templates.map { |template| template["name"] })
        .to eq(%w[rails worker])
      expect(applied_templates.map { |template| template.dig("spec", "containers", 0, "image") })
        .to eq([deployed_image, deployed_image])
    end

    context "with marked helper templates and unmarked existing secrets" do
      before do
        templates.first["tags"] = { DisposablePostgresHelpers::TAG => config.app }
        allow(config).to receive(:disposable_review_secret_resource_names).and_return(%w[secrets policy])
        allow(cp).to receive(:fetch_secret).with("test-review-123-pg-script").and_return(nil)
        allow(cp).to receive(:fetch_policy).with("test-review-123-pg-access").and_return(nil)
      end

      it "refreshes workloads without adopting skipped helper secrets" do
        command.call

        expect(applied_templates.map { |template| template["name"] }).to eq(%w[rails worker])
        expect(cp).not_to have_received(:apply_hash).with(hash_including("kind" => "secret"))
      end

      context "with an explicit helper exclusion" do
        let(:options) { { yes: true, exclude_secret_template: "test-review-123-pg" } }

        it "applies selected workloads without validating the excluded helper" do
          command.call

          expect(applied_templates.map { |template| template["name"] }).to eq(%w[rails worker])
        end
      end
    end

    context "with bare app image references" do
      let(:latest_image) { "test-review-123:9_bad" }
      let(:deployed_image) { "test-review-123:8_good" }

      it "preserves the deployed image" do
        command.call

        expect(applied_templates.map { |template| template.dig("spec", "containers", 0, "image") })
          .to eq([deployed_image, deployed_image])
      end
    end

    context "when a configured workload was renamed" do
      let(:app_workloads) { %w[web] }
      let(:templates) { [workload_template("web")] }

      it "uses the removed workload's deployed app image as the safe fallback" do
        command.call

        expect(applied_templates.dig(0, "spec", "containers", 0, "image")).to eq(deployed_image)
      end
    end

    context "when the workload list omits readiness status" do
      let(:app_workloads) { %w[node-renderer] }
      let(:templates) { [workload_template("node-renderer")] }
      let(:existing_workloads) { [existing_rails.except("status")] }

      before do
        allow(cp).to receive(:fetch_workload_with_status).with("rails").and_return(existing_rails)
      end

      it "uses workload details to find the ready fallback image" do
        command.call

        expect(cp).to have_received(:fetch_workload_with_status).with("rails")
        expect(applied_templates.dig(0, "spec", "containers", 0, "image")).to eq(deployed_image)
      end
    end

    context "when existing workloads have different deployed app images" do
      let(:app_workloads) { %w[web] }
      let(:templates) { [workload_template("web")] }
      let(:existing_workloads) do
        [
          existing_rails,
          workload_template("worker").tap do |workload|
            workload["status"] = { "readyLatest" => true }
            workload.dig("spec", "containers", 0)["image"] =
              "/org/test-org/image/test-review-123:7_other"
          end
        ]
      end

      it "fails before applying an ambiguous fallback image" do
        expect { command.call }
          .to raise_error(/Cannot safely refresh app image for workload 'web'/)
        expect(applied_templates).to be_empty
      end
    end

    context "when an unhealthy app has a partial deployment across workloads" do
      let(:app_workloads) { %w[node-renderer rails sidekiq] }
      let(:templates) do
        [
          workload_template("node-renderer"),
          workload_template("rails"),
          workload_template("sidekiq")
        ]
      end
      let(:node_renderer_image) { "/org/test-org/image/test-review-123:0754cf4" }
      let(:rails_image) { "/org/test-org/image/test-review-123:b6c1" }
      let(:existing_workloads) do
        [
          workload_template("node-renderer").tap do |workload|
            workload["status"] = { "readyLatest" => false }
            workload.dig("spec", "containers", 0)["image"] = node_renderer_image
          end,
          workload_template("rails").tap do |workload|
            workload["status"] = { "readyLatest" => false }
            workload.dig("spec", "containers", 0)["image"] = rails_image
          end,
          workload_template("sidekiq").tap do |workload|
            workload["status"] = { "readyLatest" => false }
            workload.dig("spec", "containers", 0)["image"] = rails_image
          end
        ]
      end

      it "preserves each workload's configured app image without rolling out the template image" do
        command.call

        expect(applied_templates.map { |template| template.dig("spec", "containers", 0, "image") })
          .to eq([node_renderer_image, rails_image, rails_image])
      end
    end

    context "when equivalent deployed app images use bare and linked references" do
      let(:app_workloads) { %w[web] }
      let(:templates) { [workload_template("web")] }
      let(:existing_workloads) do
        [
          existing_rails,
          workload_template("worker").tap do |workload|
            workload["status"] = { "readyLatest" => true }
            workload.dig("spec", "containers", 0)["image"] = "test-review-123:8_good"
          end
        ]
      end

      it "uses the equivalent deployed image as the safe fallback" do
        command.call

        expect(applied_templates.dig(0, "spec", "containers", 0, "image")).to eq(deployed_image)
      end
    end

    context "when an existing runner workload uses the missing-image sentinel" do
      let(:app_workloads) { %w[rails-runner] }
      let(:templates) { [workload_template("rails-runner")] }
      let(:existing_workloads) do
        [
          existing_rails,
          workload_template("rails-runner").tap do |workload|
            workload["status"] = { "readyLatest" => false }
            workload.dig("spec", "containers", 0)["image"] =
              "test-review-123:#{Controlplane::NO_IMAGE_AVAILABLE}"
          end
        ]
      end

      it "ignores the sentinel when choosing the safe fallback" do
        command.call

        expect(applied_templates.dig(0, "spec", "containers", 0, "image")).to eq(deployed_image)
      end
    end

    context "when the matching workload's latest revision is not ready" do
      let(:app_workloads) { %w[worker] }
      let(:templates) { [workload_template("worker")] }
      let(:unready_image) { "/org/test-org/image/test-review-123:7_current" }
      let(:existing_workloads) do
        [
          existing_rails,
          workload_template("worker").tap do |workload|
            workload["status"] = { "readyLatest" => false }
            workload.dig("spec", "containers", 0)["image"] = unready_image
          end
        ]
      end

      it "preserves the matching workload's configured app image" do
        command.call

        expect(applied_templates.dig(0, "spec", "containers", 0, "image")).to eq(unready_image)
      end
    end

    context "with an explicit freshly built bootstrap image" do
      let(:bootstrap_image) { "test-review-123:10_#{'a' * 40}" }
      let(:options) { { yes: true, preserve_existing_runtime: true, bootstrap_image: bootstrap_image } }
      let(:existing_workloads) do
        %w[rails worker].map do |name|
          workload_template(name).tap do |workload|
            workload["status"] = { "readyLatest" => false }
            workload.dig("spec", "containers", 0)["image"] = "test-review-123:NO_IMAGE_AVAILABLE"
          end
        end
      end

      before do
        allow(cp).to receive(:fetch_image_details).with(bootstrap_image).and_return({ "name" => bootstrap_image })
      end

      it "repairs placeholders without a ready workload or applying secret resources" do
        command.call

        expect(applied_templates.map { |template| template["name"] }).to eq(%w[rails worker])
        expect(applied_templates.map { |template| template.dig("spec", "containers", 0, "image") })
          .to eq([bootstrap_image, bootstrap_image])
      end

      it "preserves a valid unready image while repairing the other placeholder" do
        existing_workloads.first.dig("spec", "containers", 0)["image"] = deployed_image
        command.call

        expect(applied_templates.map { |template| template.dig("spec", "containers", 0, "image") })
          .to eq([deployed_image, bootstrap_image])
      end

      it "repairs a missing workload and a linked placeholder" do
        existing_workloads.shift
        existing_workloads.first.dig("spec", "containers", 0)["image"] =
          "/org/test-org/image/test-review-123:NO_IMAGE_AVAILABLE"

        command.call

        expect(applied_templates.map { |template| template.dig("spec", "containers", 0, "image") })
          .to eq([bootstrap_image, bootstrap_image])
      end

      it "repairs an empty configured image" do
        existing_workloads.first.dig("spec", "containers", 0).delete("image")

        command.call

        expect(applied_templates.first.dig("spec", "containers", 0, "image")).to eq(bootstrap_image)
      end

      it "refuses a registry miss before applying anything" do
        allow(cp).to receive(:fetch_image_details).with(bootstrap_image).and_return(nil)

        expect { command.call }.to raise_error(/Bootstrap image does not exist/)
        expect(applied_templates).to be_empty
      end

      it "refuses a foreign existing image instead of overwriting it" do
        existing_workloads.first.dig("spec", "containers", 0)["image"] = "other-app:8_#{'a' * 40}"

        expect { command.call }.to raise_error(/Cannot bootstrap a foreign workload image/)
        expect(applied_templates).to be_empty
      end

      context "with a foreign bootstrap image" do
        let(:bootstrap_image) { "other-app:10_#{'a' * 40}" }

        it "refuses it before applying anything" do
          expect { command.call }.to raise_error(/Bootstrap image must belong/)
          expect(applied_templates).to be_empty
        end
      end
    end

    context "without a deployed app image" do
      let(:existing_rails) { nil }

      it "fails before applying templates" do
        expect { command.call }
          .to raise_error(/Cannot safely refresh app image for workload 'rails'/)
        expect(applied_templates).to be_empty
      end
    end

    context "when runtime preservation is requested for a missing app" do
      before do
        allow(cp).to receive(:fetch_workloads).and_return(nil)
        allow(cp).to receive(:fetch_gvc!).and_raise(
          "Can't find app 'test-review-123', please create it with 'cpflow setup-app -a test-review-123'."
        )
      end

      it "uses the established missing-app error" do
        expect { command.call }
          .to raise_error("Can't find app 'test-review-123', " \
                          "please create it with 'cpflow setup-app -a test-review-123'.")
        expect(cp).to have_received(:fetch_gvc!)
        expect(applied_templates).to be_empty
      end
    end

    context "without runtime preservation" do
      let(:options) { { yes: true, preserve_existing_runtime: false } }

      it "keeps ordinary template application behavior" do
        command.call

        expect(applied_templates.map { |template| template["name"] })
          .to eq(%w[test-review-123-pg rails worker])
        expect(applied_templates.drop(1).map { |template| template.dig("spec", "containers", 0, "image") })
          .to eq([latest_image, latest_image])
      end
    end
  end
end
# rubocop:enable RSpec/MultipleMemoizedHelpers
