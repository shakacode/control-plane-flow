# frozen_string_literal: true

require "spec_helper"

# rubocop:disable RSpec/IndexedLet
describe Command::CleanupStaleApps do
  let!(:app_prefix) { dummy_test_app_prefix("stale-app") }

  describe ".OPTIONS" do
    it "keeps the cleanup mode option scoped to cleanup-stale-apps" do
      expect(described_class::OPTIONS.map { |option| option[:name] }).to include(:mode)
      expect(Command::Base.all_options.map { |option| option[:name] }).not_to include(:mode)
    end
  end

  describe "#confirm_action" do
    let(:config) { instance_double(Config, options: { mode: mode, yes: false }) }
    let(:command) { described_class.new(config) }

    before do
      allow(command).to receive(:stale_apps).and_return([{ name: "app-1" }, { name: "app-2" }])
      allow(Shell).to receive(:confirm).and_return(false)
    end

    context "with delete mode" do
      let(:mode) { "delete" }

      it "confirms app deletion" do
        command.send(:confirm_action)

        expect(Shell).to have_received(:confirm).with(include("delete these 2 apps"))
      end
    end

    context "with stop mode" do
      let(:mode) { "stop" }

      it "confirms workload suspension" do
        command.send(:confirm_action)

        expect(Shell).to have_received(:confirm).with(include("suspend configured workloads in these 2 apps"))
      end
    end
  end

  describe "#stale_apps" do
    let(:config) { instance_double(Config, app: "dummy-test", options: {}) }
    let(:cp) { instance_double(Controlplane) }
    let(:command) { described_class.new(config) }
    let(:gvc) { { "name" => "dummy-test-image-less", "created" => "2000-01-01T00:00:00Z" } }

    before do
      allow(config).to receive(:[]).with(:stale_app_image_deployed_days).and_return(5)
      allow(command).to receive(:cp).and_return(cp)
      allow(cp).to receive(:gvc_query).with("dummy-test").and_return({ "items" => [gvc] })
      allow(cp).to receive(:query_images).with(gvc.fetch("name")).and_return({ "items" => [] })
      allow(cp).to receive(:latest_image_from)
        .with([], app_name: gvc.fetch("name"), name_only: false)
        .and_return(nil)
    end

    it "uses the GVC creation date when the app has no images" do
      expect(command.send(:stale_apps)).to eq([
                                                {
                                                  name: gvc.fetch("name"),
                                                  date: DateTime.parse(gvc.fetch("created"))
                                                }
                                              ])
    end

    context "when the GVC has no creation date" do
      let(:gvc) { { "name" => "dummy-test-image-less", "created" => nil } }

      it "skips the app instead of raising" do
        expect(command.send(:stale_apps)).to eq([])
      end
    end
  end

  describe "recorded stops" do
    let(:config) { instance_double(Config, app: "preview", options: { mode: "stop", record_stops: true }) }
    let(:command) { described_class.new(config) }
    let(:client) { instance_double(Controlplane) }
    let(:cleanup) { instance_double(ReviewCleanup) }

    before do
      allow(command).to receive(:cp).and_return(client)
      allow(config).to receive(:[]).with(:stale_app_image_deployed_days).and_return(5)
      allow(config).to receive(:find_app_config).with("preview-42").and_return(
        app_workloads: ["web"], additional_workloads: ["cache"]
      )
      allow(ReviewCleanup).to receive(:new).with(client, "preview-42").and_return(cleanup)
      allow(cleanup).to receive(:with_lock).and_yield(cleanup)
      allow(cleanup).to receive(:stop)
      allow(client).to receive(:fetch_gvc).with("preview-42").and_return("created" => "2020-01-01")
      allow(client).to receive(:query_images).with("preview-42", partial_gvc_match: false).and_return("items" => [])
      allow(client).to receive(:latest_image_from).and_return(nil)
    end

    it "only stops numbered apps with a matching prefix" do
      %w[other-preview-42 preview-production preview-42].each { |app| command.send(:process_app, app) }
      expect(cleanup).to have_received(:stop).with(%w[web cache]).once
    end

    it "reports a held lock after processing the remaining apps" do
      allow(command).to receive(:validate_recorded_stops!)
      apps = [{ name: "preview-41" }, { name: "preview-42" }]
      allow(command).to receive_messages(stale_apps: apps, confirm_action: true)
      allow(command).to receive(:record_stops).with("preview-41").and_raise(ReviewCleanup::Failure)
      allow(command).to receive(:record_stops).with("preview-42")

      expect { command.call }.to raise_error(/preview-41/)
      expect(command).to have_received(:record_stops).with("preview-42")
    end

    it "continues to the next app when the age lookup fails" do
      allow(command).to receive(:validate_recorded_stops!)
      apps = [{ name: "preview-41" }, { name: "preview-42" }]
      allow(command).to receive_messages(stale_apps: apps, confirm_action: true)
      allow(config).to receive(:find_app_config).with("preview-41").and_return(
        app_workloads: ["web"], additional_workloads: []
      )
      allow(ReviewCleanup).to receive(:new).with(client, "preview-41").and_return(cleanup)
      allow(client).to receive(:fetch_gvc).with("preview-41").and_raise("lookup failed")

      expect { command.call }.to raise_error(/Review cleanup failed for preview-41/)
      expect(cleanup).to have_received(:stop).with(%w[web cache]).once
    end

    it "continues discovery past a failing app and reports it after processing valid apps" do
      allow(command).to receive_messages(validate_recorded_stops!: nil, confirm_action: true)
      gvcs = [
        { "name" => "preview-41", "created" => "2020-01-01T00:00:00Z" },
        { "name" => "preview-42", "created" => "2020-01-01T00:00:00Z" }
      ]
      allow(client).to receive(:gvc_query).with("preview").and_return("items" => gvcs)
      allow(client).to receive(:query_images).with("preview-41").and_raise("image query failed")
      allow(client).to receive(:query_images).with("preview-42").and_return("items" => [])

      expect { command.call }.to raise_error(/Review cleanup failed for preview-41/)
      expect(cleanup).to have_received(:stop).with(%w[web cache]).once
    end

    it "never inspects apps outside the numbered prefix" do
      allow(command).to receive(:validate_recorded_stops!)
      gvcs = %w[other-preview-42 preview-production].map { |name| { "name" => name, "created" => "2020-01-01" } }
      allow(client).to receive(:gvc_query).with("preview").and_return("items" => gvcs)

      expect { command.call }.to output(/No stale apps found/).to_stderr
    end

    it "rejects bad configuration before locking" do
      allow(config).to receive(:find_app_config).with("preview-42").and_return(nil)
      expect { command.send(:process_app, "preview-42") }.to raise_error(ReviewCleanup::Failure)
      expect(cleanup).not_to have_received(:with_lock)
    end

    it "rejects malformed workload names before locking" do
      allow(config).to receive(:find_app_config).with("preview-42").and_return(
        app_workloads: ["web"], additional_workloads: ["bad name"]
      )
      expect { command.send(:process_app, "preview-42") }.to raise_error(/invalid workload names/)
      expect(cleanup).not_to have_received(:with_lock)
    end

    it "rechecks image age under the lock" do
      allow(client).to receive(:latest_image_from).and_return("created" => DateTime.now.to_s)
      command.send(:process_app, "preview-42")
      expect(cleanup).to have_received(:with_lock)
      expect(cleanup).not_to have_received(:stop)
    end

    it "refuses the default delete mode before discovering targets" do
      allow(config).to receive(:options).and_return(record_stops: true)
      expect { command.call }.to raise_error(/requires --mode=stop/)
    end
  end

  describe "#process_app" do
    let(:config) do
      instance_double(
        Config,
        options: { mode: "stop" },
        find_app_config: {
          app_workloads: ["rails"],
          additional_workloads: ["postgres"]
        }
      )
    end
    let(:cp) do
      instance_double(
        Controlplane,
        fetch_workloads: {
          "items" => [
            { "name" => "postgres" },
            { "name" => "unconfigured-worker" }
          ]
        },
        set_workload_suspend: true
      )
    end
    let(:command) { described_class.new(config) }

    before do
      allow(command).to receive(:cp).and_return(cp)
      allow(command).to receive(:run_cpflow_command)
    end

    it "stops only configured workloads that exist in the stale app" do
      command.send(:process_app, "stale-app")

      expect(cp).to have_received(:fetch_workloads).with("stale-app")
      expect(cp).to have_received(:set_workload_suspend)
        .with("postgres", true, "stale-app", missing_ok: true).once
      expect(cp).not_to have_received(:set_workload_suspend).with("rails", true, "stale-app", missing_ok: true)
      expect(cp).not_to have_received(:set_workload_suspend)
        .with("unconfigured-worker", true, "stale-app", missing_ok: true)
    end

    it "skips workload suspension when the stale app disappears before it is stopped" do
      allow(cp).to receive(:fetch_workloads).with("stale-app").and_return(nil)

      expect { command.send(:process_app, "stale-app") }.not_to raise_error
      expect(cp).not_to have_received(:set_workload_suspend)
    end

    it "continues to later workloads when a listed workload disappears before suspension" do
      api = instance_double(ControlplaneApi)
      live_cp = Controlplane.allocate.tap do |instance|
        instance.instance_variable_set(:@api, api)
        instance.instance_variable_set(:@gvc, "unused")
        instance.instance_variable_set(:@org, "my-org")
      end
      allow(api).to receive(:workload_list)
        .with(org: "my-org", gvc: "stale-app")
        .and_return("items" => [{ "name" => "rails" }, { "name" => "postgres" }])
      allow(api).to receive(:workload_get)
        .with(org: "my-org", gvc: "stale-app", workload: "rails")
        .and_return(nil)
      allow(api).to receive(:workload_get)
        .with(org: "my-org", gvc: "stale-app", workload: "postgres")
        .and_return("spec" => { "defaultOptions" => { "suspend" => false } })
      allow(api).to receive(:update_workload).and_return(true)
      allow(command).to receive(:cp).and_return(live_cp)

      expect { command.send(:process_app, "stale-app") }.not_to raise_error
      expect(api).to have_received(:workload_get).with(org: "my-org", gvc: "stale-app", workload: "rails").ordered
      expect(api).to have_received(:workload_get)
        .with(org: "my-org", gvc: "stale-app", workload: "postgres").ordered
      expect(api).to have_received(:update_workload).with(
        org: "my-org",
        gvc: "stale-app",
        workload: "postgres",
        data: { "spec" => { "defaultOptions" => { "suspend" => true } } }
      )
    end

    it "raises when the stale app config does not define app_workloads" do
      allow(config).to receive(:find_app_config)
        .with("stale-app")
        .and_return({ additional_workloads: ["postgres"] })

      expect { command.send(:process_app, "stale-app") }
        .to raise_error("Can't find option 'app_workloads' for app 'stale-app' in 'controlplane.yml'.")
      expect(cp).not_to have_received(:fetch_workloads)
      expect(cp).not_to have_received(:set_workload_suspend)
    end

    it "raises when the stale app config does not define additional_workloads" do
      allow(config).to receive(:find_app_config)
        .with("stale-app")
        .and_return({ app_workloads: ["rails"] })

      expect { command.send(:process_app, "stale-app") }
        .to raise_error("Can't find option 'additional_workloads' for app 'stale-app' in 'controlplane.yml'.")
      expect(cp).not_to have_received(:fetch_workloads)
      expect(cp).not_to have_received(:set_workload_suspend)
    end

    [nil, "rails"].each do |invalid_workloads|
      it "raises when app_workloads is #{invalid_workloads.nil? ? 'blank' : 'not an array'}" do
        allow(config).to receive(:find_app_config)
          .with("stale-app")
          .and_return({ app_workloads: invalid_workloads, additional_workloads: ["postgres"] })

        expect { command.send(:process_app, "stale-app") }
          .to raise_error("Option 'app_workloads' for app 'stale-app' in 'controlplane.yml' must be an array.")
        expect(cp).not_to have_received(:fetch_workloads)
        expect(cp).not_to have_received(:set_workload_suspend)
      end
    end
  end

  context "when 'stale_app_image_deployed_days' is not defined" do
    let!(:app) { dummy_test_app("nothing") }

    it "raises error" do
      result = run_cpflow_command("cleanup-stale-apps", "-a", app)

      expect(result[:status]).not_to eq(0)
      expect(result[:stderr]).to include("Can't find option 'stale_app_image_deployed_days'")
    end
  end

  context "when --mode value is invalid" do
    let!(:app) { dummy_test_app }

    it "rejects the command" do
      result = run_cpflow_command("cleanup-stale-apps", "-a", app, "--mode=pause")

      expect(result[:status]).not_to eq(0)
      expect(result[:stderr]).to include("Invalid value provided for option --mode.")
    end
  end

  context "when there are no stale apps to act on" do
    let!(:app) { dummy_test_app }

    it "displays message" do
      result = run_cpflow_command("cleanup-stale-apps", "-a", app)

      expect(result[:status]).to eq(0)
      expect(result[:stderr]).to include("No stale apps found")
    end
  end

  context "when there are stale apps" do
    let!(:app1) { dummy_test_app("stale-app") }
    let!(:app2) { dummy_test_app("stale-app") }

    before do
      run_cpflow_command!("apply-template", "app", "postgres-with-volume", "-a", app1)
      run_cpflow_command!("apply-template", "app", "postgres-with-volume", "-a", app2)
      run_cpflow_command!("build-image", "-a", app1)
      run_cpflow_command!("build-image", "-a", app2)
    end

    after do
      run_cpflow_command!("delete", "-a", app1, "--yes")
      run_cpflow_command!("delete", "-a", app2, "--yes")
    end

    it "asks for confirmation and does nothing", :slow do
      allow(Shell).to receive(:confirm).with(include("delete these 2 apps")).and_return(false)

      travel_to_days_later(30)
      result = run_cpflow_command("cleanup-stale-apps", "-a", app_prefix)
      travel_back

      expect(Shell).to have_received(:confirm).once
      expect(result[:status]).to eq(0)
      expect(result[:stderr]).not_to include("Deleting app")
    end

    it "uses workload-suspension wording when --mode=stop and does nothing on declined confirmation", :slow do
      allow(Shell).to receive(:confirm).with(include("suspend configured workloads in these 2 apps")).and_return(false)

      travel_to_days_later(30)
      result = run_cpflow_command("cleanup-stale-apps", "-a", app_prefix, "--mode=stop")
      travel_back

      expect(Shell).to have_received(:confirm).once
      expect(result[:status]).to eq(0)
      expect(result[:stderr]).not_to include("Deleting app")
      expect(result[:stderr]).not_to include("Stopping workload")
    end

    it "asks for confirmation and stops stale apps when --mode=stop", :slow do
      allow(Shell).to receive(:confirm).with(include("suspend configured workloads in these 2 apps")).and_return(true)

      travel_to_days_later(30)
      result = run_cpflow_command("cleanup-stale-apps", "-a", app_prefix, "--mode=stop")
      travel_back

      expect(Shell).to have_received(:confirm).once
      expect(result[:status]).to eq(0)
      expect(result[:stderr]).not_to include("Deleting app")
      # Per-app header gives the workload-stop output app-name context in CI logs.
      expect(result[:stderr]).to include("Stopping app '#{app1}'")
      expect(result[:stderr]).to include("Stopping app '#{app2}'")
      stop_lines = result[:stderr].scan(/Stopping workload 'postgres'[.]+? done!/)
      expect(stop_lines.length).to eq(2),
                                   "expected exactly 2 'Stopping workload postgres' lines; got: #{result[:stderr]}"
    end

    it "asks for confirmation and deletes stale apps", :slow do
      allow(Shell).to receive(:confirm).with(include("delete these 2 apps")).and_return(true)

      travel_to_days_later(30)
      result = run_cpflow_command("cleanup-stale-apps", "-a", app_prefix)
      travel_back

      expect(Shell).to have_received(:confirm).once
      expect(result[:status]).to eq(0)
      expect(result[:stderr]).to match(/Deleting volumeset 'postgres-volume' from app '#{app1}'[.]+? done!/)
      expect(result[:stderr]).to match(/Deleting app '#{app1}'[.]+? done!/)
      expect(result[:stderr]).to match(/Deleting image '#{app1}:1' from app '#{app1}'[.]+? done!/)
      expect(result[:stderr]).to match(/Deleting volumeset 'postgres-volume' from app '#{app2}'[.]+? done!/)
      expect(result[:stderr]).to match(/Deleting app '#{app2}'[.]+? done!/)
      expect(result[:stderr]).to match(/Deleting image '#{app2}:1' from app '#{app2}'[.]+? done!/)
    end

    it "skips confirmation and deletes stale apps", :slow do
      allow(Shell).to receive(:confirm).and_return(false)

      travel_to_days_later(30)
      result = run_cpflow_command("cleanup-stale-apps", "-a", app_prefix, "--yes")
      travel_back

      expect(Shell).not_to have_received(:confirm)
      expect(result[:status]).to eq(0)
      expect(result[:stderr]).to match(/Deleting volumeset 'postgres-volume' from app '#{app1}'[.]+? done!/)
      expect(result[:stderr]).to match(/Deleting app '#{app1}'[.]+? done!/)
      expect(result[:stderr]).to match(/Deleting image '#{app1}:1' from app '#{app1}'[.]+? done!/)
      expect(result[:stderr]).to match(/Deleting volumeset 'postgres-volume' from app '#{app2}'[.]+? done!/)
      expect(result[:stderr]).to match(/Deleting app '#{app2}'[.]+? done!/)
      expect(result[:stderr]).to match(/Deleting image '#{app2}:1' from app '#{app2}'[.]+? done!/)
    end

    it "skips confirmation and stops stale apps when --mode=stop --yes", :slow do
      allow(Shell).to receive(:confirm).and_return(false)

      travel_to_days_later(30)
      result = run_cpflow_command("cleanup-stale-apps", "-a", app_prefix, "--mode=stop", "--yes")
      travel_back

      expect(Shell).not_to have_received(:confirm)
      expect(result[:status]).to eq(0)
      expect(result[:stderr]).not_to include("Deleting app")
      # Per-app header gives the workload-stop output app-name context in CI logs.
      expect(result[:stderr]).to include("Stopping app '#{app1}'")
      expect(result[:stderr]).to include("Stopping app '#{app2}'")
      stop_lines = result[:stderr].scan(/Stopping workload 'postgres'[.]+? done!/)
      expect(stop_lines.length).to eq(2),
                                   "expected exactly 2 'Stopping workload postgres' lines; got: #{result[:stderr]}"
    end
  end

  context "with multiple apps" do
    let!(:app1) { dummy_test_app("stale-app") }
    let!(:app2) { dummy_test_app("stale-app") }
    let!(:app3) { dummy_test_app("stale-app") }
    let!(:app4) { dummy_test_app("stale-app") }

    before do
      run_cpflow_command!("apply-template", "app", "-a", app1)
      run_cpflow_command!("apply-template", "app", "-a", app2)
      run_cpflow_command!("apply-template", "app", "-a", app3)
      run_cpflow_command!("apply-template", "app", "-a", app4)
    end

    after do
      run_cpflow_command!("delete", "-a", app1, "--yes")
      run_cpflow_command!("delete", "-a", app2, "--yes")
      run_cpflow_command!("delete", "-a", app3, "--yes")
      run_cpflow_command!("delete", "-a", app4, "--yes")
    end

    it "lists correct stale apps", :slow do
      allow(Shell).to receive(:confirm).with(include("3 apps")).and_return(false)

      # We need to stub the image from app3 to have the current date,
      # as Control Plane does not allow manipulating the creation date of an image
      allow_any_instance_of(Controlplane).to receive(:query_images).and_wrap_original do |original, *args, &block| # rubocop:disable RSpec/AnyInstance
        original_return = original.call(*args, &block)
        original_return["items"].each do |item|
          item["created"] = Time.now.to_s if item["name"].start_with?("#{app3}:")
        end
        original_return
      end

      # Apps with old image, will be listed
      run_cpflow_command!("build-image", "-a", app1)
      run_cpflow_command!("build-image", "-a", app2)
      travel_to_days_later(30)
      # App with new image, wont't be listed
      run_cpflow_command!("build-image", "-a", app3)
      # app4 has no image; its old GVC date is used as the fallback, so it is listed
      result = run_cpflow_command("cleanup-stale-apps", "-a", app_prefix)
      travel_back

      expect(Shell).to have_received(:confirm).once
      expect(result[:status]).to eq(0)
      expect(result[:stderr]).to include("- #{app1}")
      expect(result[:stderr]).to include("- #{app2}")
      expect(result[:stderr]).not_to include("- #{app3}")
      expect(result[:stderr]).to include("- #{app4}")
    end
  end
end
# rubocop:enable RSpec/IndexedLet
