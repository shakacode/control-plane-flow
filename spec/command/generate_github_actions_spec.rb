# frozen_string_literal: true

require "spec_helper"
require "open3"
require "pathname"
require "tmpdir"
require "yaml"

describe Command::GenerateGithubActions, :enable_validations, :without_config_file do
  def build_action_path
    shared_action_path("cpflow-build-docker-image")
  end

  def review_app_workflow_path
    playground.join(".github/workflows/cpflow-deploy-review-app.yml")
  end

  def reusable_review_app_workflow_path
    shared_workflow_path("cpflow-deploy-review-app")
  end

  def staging_workflow_path
    playground.join(".github/workflows/cpflow-deploy-staging.yml")
  end

  def reusable_staging_workflow_path
    shared_workflow_path("cpflow-deploy-staging")
  end

  def delete_review_workflow_path
    playground.join(".github/workflows/cpflow-delete-review-app.yml")
  end

  def reusable_delete_review_workflow_path
    shared_workflow_path("cpflow-delete-review-app")
  end

  def cleanup_stale_review_apps_workflow_path
    playground.join(".github/workflows/cpflow-cleanup-stale-review-apps.yml")
  end

  def reusable_cleanup_stale_review_apps_workflow_path
    shared_workflow_path("cpflow-cleanup-stale-review-apps")
  end

  def help_workflow_path
    playground.join(".github/workflows/cpflow-help-command.yml")
  end

  def reusable_help_workflow_path
    shared_workflow_path("cpflow-help-command")
  end

  def pr_open_help_workflow_path
    playground.join(".github/workflows/cpflow-review-app-help.yml")
  end

  def reusable_pr_open_help_workflow_path
    shared_workflow_path("cpflow-review-app-help")
  end

  def review_app_url_ruby_script
    match = reusable_review_app_workflow_path.read.match(
      /ruby -ruri -e '\n(?<script>.*?)\n\s*' "\$\{workload_name\}"/m
    )

    match[:script].lines.map { |line| line.delete_prefix("                  ") }.join
  end

  def run_review_app_url_script(**args)
    script_args = args.fetch_values(:workload_name, :workload_url, :app_domain_template, :app_name)
    stdout, stderr, status = Open3.capture3("ruby", "-ruri", "-e", review_app_url_ruby_script, *script_args)

    expect(stderr).to eq("")
    expect(status).to be_success
    stdout.strip
  end

  def run_review_app_url_step(workload_json:, gvc_json:, verified_endpoint:) # rubocop:disable Metrics/MethodLength
    workflow = YAML.load_file(reusable_review_app_workflow_path, aliases: true)
    script = workflow.dig("jobs", "deploy", "steps").find { |step| step["id"] == "workload" }.fetch("run")

    Dir.mktmpdir("cpflow-review-app-url") do |tmpdir|
      tmp_path = Pathname.new(tmpdir)
      bin_path = tmp_path.join("bin")
      bin_path.mkdir
      workload_path = tmp_path.join("workload.json")
      gvc_path = tmp_path.join("gvc.json")
      output_path = tmp_path.join("github-output")

      workload_path.write(JSON.generate(workload_json))
      gvc_path.write(JSON.generate(gvc_json))
      bin_path.join("cpln").write(<<~BASH)
        #!/usr/bin/env bash
        set -euo pipefail
        case "$1 $2" in
          "workload get") cat "${CPFLOW_TEST_WORKLOAD_JSON}" ;;
          "gvc get") cat "${CPFLOW_TEST_GVC_JSON}" ;;
          *) exit 2 ;;
        esac
      BASH
      FileUtils.chmod(0o755, bin_path.join("cpln"))

      env = {
        "PATH" => "#{bin_path}:#{ENV.fetch('PATH')}",
        "BASH_ENV" => "/dev/null",
        "ENV" => "/dev/null",
        "GITHUB_OUTPUT" => output_path.to_s,
        "CPFLOW_TEST_WORKLOAD_JSON" => workload_path.to_s,
        "CPFLOW_TEST_GVC_JSON" => gvc_path.to_s,
        "PRIMARY_WORKLOAD" => "rails",
        "APP_NAME" => "hichee-review-9652",
        "CPLN_ORG" => "hichee-staging",
        "VERIFIED_WORKLOAD_ENDPOINT" => verified_endpoint
      }
      stdout, stderr, status = Open3.capture3(env, "bash", stdin_data: script)

      [stdout, stderr, status, output_path.exist? ? output_path.read : ""]
    end
  end

  def command_body_match_expression(command)
    %(contains(fromJson('["#{command}","#{command}\\n","#{command}\\r\\n"]'), github.event.comment.body))
  end

  def promote_workflow_path
    playground.join(".github/workflows/cpflow-promote-staging-to-production.yml")
  end

  def reusable_promote_workflow_path
    shared_workflow_path("cpflow-promote-staging-to-production")
  end

  def setup_action_path
    shared_action_path("cpflow-setup-environment")
  end

  def pin_cpflow_ref_path
    playground.join("bin/pin-cpflow-github-ref")
  end

  def test_cpflow_flow_path
    playground.join("bin/test-cpflow-github-flow")
  end

  def detect_release_action_path
    shared_action_path("cpflow-detect-release-phase")
  end

  def wait_for_health_action_path
    shared_action_path("cpflow-wait-for-health")
  end

  def run_wait_for_health_action( # rubocop:disable Metrics/MethodLength, Metrics/ParameterLists
    workload_json:,
    deployments_json:,
    deployments_error: "",
    curl_statuses: {},
    workload_errors: [],
    max_retries: 1
  )
    action = YAML.load_file(wait_for_health_action_path, aliases: true)
    script = action.fetch("runs").fetch("steps").find { |step| step["id"] == "poll" }.fetch("run")

    Dir.mktmpdir("cpflow-wait-for-health") do |tmpdir|
      tmp_path = Pathname.new(tmpdir)
      bin_path = tmp_path.join("bin")
      bin_path.mkdir
      workload_path = tmp_path.join("workload.json")
      deployments_path = tmp_path.join("deployments.json")
      curl_statuses_path = tmp_path.join("curl-statuses.json")
      workload_errors_path = tmp_path.join("workload-errors.json")
      workload_get_count_path = tmp_path.join("workload-get-count")
      output_path = tmp_path.join("github-output")

      workload_path.write(JSON.generate(workload_json))
      deployments_path.write(JSON.generate(deployments_json))
      curl_statuses_path.write(JSON.generate(curl_statuses))
      workload_errors_path.write(JSON.generate(workload_errors))
      bin_path.join("cpln").write(<<~BASH)
        #!/usr/bin/env bash
        set -euo pipefail
        case "$2" in
          get)
            count="$(( $(cat "${CPFLOW_TEST_WORKLOAD_GET_COUNT}" 2>/dev/null || echo 0) + 1 ))"
            printf '%s' "${count}" > "${CPFLOW_TEST_WORKLOAD_GET_COUNT}"
            error="$(jq -r --argjson i "${count}" '.[$i - 1] // empty' "${CPFLOW_TEST_WORKLOAD_ERRORS_JSON}")"
            if [[ -n "${error}" ]]; then
              printf '%s\n' "${error}" >&2
              exit 1
            fi
            cat "${CPFLOW_TEST_WORKLOAD_JSON}"
            ;;
          get-deployments)
            if [[ -n "${CPFLOW_TEST_DEPLOYMENTS_ERROR:-}" ]]; then
              printf '%s\n' "${CPFLOW_TEST_DEPLOYMENTS_ERROR}" >&2
              exit 1
            fi
            cat "${CPFLOW_TEST_DEPLOYMENTS_JSON}"
            ;;
          *) exit 2 ;;
        esac
      BASH
      bin_path.join("curl").write(<<~BASH)
        #!/usr/bin/env bash
        set -euo pipefail
        endpoint="${*: -1}"
        status="$(jq -r --arg endpoint "${endpoint}" '.[$endpoint] // empty' "${CPFLOW_TEST_CURL_STATUSES_JSON}")"
        if [[ -z "${status}" ]]; then
          case "${endpoint}" in
            *.cpln.app|*.cpln.app/) status="000" ;;
            *) status="200" ;;
          esac
        fi
        printf '%s' "${status}"
        [[ "${status}" != "000" ]]
      BASH
      FileUtils.chmod(0o755, [bin_path.join("cpln"), bin_path.join("curl")])

      env = {
        "PATH" => "#{bin_path}:#{ENV.fetch('PATH')}",
        "BASH_ENV" => "/dev/null",
        "ENV" => "/dev/null",
        "GITHUB_OUTPUT" => output_path.to_s,
        "CPFLOW_TEST_WORKLOAD_JSON" => workload_path.to_s,
        "CPFLOW_TEST_DEPLOYMENTS_JSON" => deployments_path.to_s,
        "CPFLOW_TEST_DEPLOYMENTS_ERROR" => deployments_error,
        "CPFLOW_TEST_CURL_STATUSES_JSON" => curl_statuses_path.to_s,
        "CPFLOW_TEST_WORKLOAD_ERRORS_JSON" => workload_errors_path.to_s,
        "CPFLOW_TEST_WORKLOAD_GET_COUNT" => workload_get_count_path.to_s,
        "CPFLOW_WORKLOAD_NAME" => "rails",
        "CPFLOW_APP_NAME" => "hichee-review-9652",
        "CPFLOW_ORG" => "hichee-staging",
        "CPFLOW_MAX_RETRIES" => max_retries.to_s,
        "CPFLOW_INTERVAL_SECONDS" => "0",
        "CPFLOW_ACCEPTED_STATUSES" => "200 301 302",
        "CPFLOW_CURL_MAX_TIME" => "1"
      }
      stdout, stderr, status = Open3.capture3(env, "bash", stdin_data: script)

      workload_get_count = workload_get_count_path.exist? ? workload_get_count_path.read.to_i : 0
      [stdout, stderr, status, output_path.exist? ? output_path.read : "", workload_get_count]
    end
  end

  def delete_app_script_path
    Cpflow.root_path.join(".github/actions/cpflow-delete-control-plane-app/delete-app.sh")
  end

  def generated_action_path(name)
    playground.join(".github/actions/#{name}/action.yml")
  end

  def write_vendored_action(name, contents)
    FileUtils.mkdir_p(generated_action_path(name).dirname)
    generated_action_path(name).write(contents)
  end

  def generated_yaml_paths
    Dir.glob(playground.join(".github/**/*.yml"))
  end

  def generated_tree_snapshot
    Dir.glob([playground.join(".github/**/*"), playground.join("bin/**/*")], File::FNM_DOTMATCH)
       .select { |path| File.file?(path) }.to_h do |path|
      [path, File.binread(path)]
    end
  end

  def with_stubbed_actionlint
    Dir.mktmpdir("cpflow-actionlint") do |directory|
      actionlint = Pathname(directory).join("actionlint")
      actionlint.write("#!/bin/sh\nexit 0\n")
      actionlint.chmod(0o755)
      yield({ "PATH" => "#{directory}:#{ENV.fetch('PATH')}", "BASH_ENV" => "/dev/null", "ENV" => "/dev/null" })
    end
  end

  def shared_yaml_paths
    Dir.glob(Cpflow.root_path.join(".github/workflows/cpflow-*.yml").to_s) +
      Dir.glob(Cpflow.root_path.join(".github/actions/cpflow-*/*.yml").to_s)
  end

  def shared_action_path(name)
    Cpflow.root_path.join(".github/actions/#{name}/action.yml")
  end

  def shared_workflow_path(name)
    Cpflow.root_path.join(".github/workflows/#{name}.yml")
  end

  let(:playground) { Pathname.new(Dir.mktmpdir("cpflow-github-actions")) }

  after do
    FileUtils.remove_entry(playground.to_s) if playground.exist?
  end

  context "when the cpflow GitHub Actions files do not exist yet" do
    before do
      inside_dir(playground) do
        Cpflow::Cli.start([described_class::NAME])
      end
    end

    it "creates the expected workflow and action files" do
      expect(review_app_workflow_path).to exist
      expect(build_action_path).to exist
      expect(setup_action_path).to exist
      expect(pin_cpflow_ref_path).to exist
      expect(test_cpflow_flow_path).to exist
      expect(pin_cpflow_ref_path).to be_executable
      expect(test_cpflow_flow_path).to be_executable
    end

    # Issue #510: downstream repositories carry only wrappers and one pinned ref.
    it "does not populate app-owned hooks or copy cpflow actions into the caller repository" do
      expect(described_class.generated_files.grep(%r{\A\.github/actions/})).to eq([])
      expect(playground.join(".github/actions")).not_to exist
      expect(playground.join(".github/cpflow-hooks")).not_to exist
    end

    it "loads cpflow actions from the pinned .cpflow checkout" do
      workflow_paths = Dir.glob(Cpflow.root_path.join(".github/workflows/cpflow-*.yml").to_s) +
                       Dir.glob(playground.join(".github/workflows/cpflow-*.yml").to_s)
      checked_jobs = 0

      workflow_paths.each do |path|
        pinned_ref = path.start_with?(playground.to_s) ? "v#{Cpflow::VERSION}" : "${{ job.workflow_sha }}"

        YAML.load_file(path, aliases: true).fetch("jobs").each do |job_name, job|
          steps = Array(job["steps"])
          local_actions = steps.each_index.select { |index| steps[index]["uses"]&.start_with?("./") }
          if File.basename(path) == "cpflow-promote-staging-to-production.yml" && job_name == "promote-to-production"
            local_actions.reject! do |index|
              %w[./.github/cpflow-hooks/promote-pre-deploy ./.github/cpflow-hooks/promote-post-deploy]
                .include?(steps[index]["uses"])
            end
          end
          next if local_actions.empty?

          checked_jobs += 1
          local_actions.each do |index|
            uses = steps[index].fetch("uses")
            expect(uses).to match(%r{\A\./\.cpflow/\.github/actions/cpflow-[a-z0-9-]+\z}), "#{path} job #{job_name}"
            expect(Cpflow.root_path.join(uses.delete_prefix("./.cpflow/"), "action.yml")).to exist
          end

          checkout = steps.take(local_actions.first).find do |step|
            step["uses"]&.start_with?("actions/checkout@") && step.dig("with", "path") == ".cpflow"
          end
          expect(checkout).not_to be_nil, "#{path} job #{job_name} must check out .cpflow before its actions"
          expect(checkout.fetch("with")).to include("ref" => pinned_ref, "persist-credentials" => false)
        end
      end

      expect(checked_jobs).to be >= 9
    end

    # The review-app jobs read caller files only from the `app` checkout, so the
    # actions that receive CPLN_TOKEN_STAGING never come from the caller's revision.
    it "does not check out the caller repository at the workspace root in review-app jobs" do
      [
        [reusable_review_app_workflow_path, "deploy"],
        [reusable_delete_review_workflow_path, "delete-review-app"],
        [reusable_cleanup_stale_review_apps_workflow_path, "cleanup"]
      ].each do |path, job_name|
        checkouts = YAML.load_file(path, aliases: true).dig("jobs", job_name, "steps").select do |step|
          step["uses"]&.start_with?("actions/checkout@")
        end

        expect(checkouts.map { |step| step.dig("with", "path") }).to eq([".cpflow", "app"]), "#{path} #{job_name}"
      end
    end

    it "builds cpflow from the .cpflow checkout by default" do
      setup_action = YAML.load_file(setup_action_path, aliases: true)
      install_step = setup_action.fetch("runs").fetch("steps").find do |step|
        step["name"] == "Install Control Plane CLI and cpflow gem"
      end

      expect(setup_action.dig("inputs", "cpflow_source_directory", "default")).to eq(".cpflow")
      expect(install_step).not_to be_nil
      expect(install_step.dig("env", "CPFLOW_SOURCE_DIR")).to eq("${{ inputs.cpflow_source_directory }}")
    end

    it "installs cpflow from the checked-out upstream repository by default" do
      contents = setup_action_path.read

      expect(contents).to include("CPFLOW_SOURCE_DIR: ${{ inputs.cpflow_source_directory }}")
      expect(contents).to include('cd "${cpflow_source_dir}"')
      expect(contents).to include('if [[ ! -f "${cpflow_source_dir}/cpflow.gemspec" ]]; then')
      expect(contents).to include("gem build cpflow.gemspec")
      expect(contents).to include('gem install "${cpflow_gem}" --no-document')
      expect(contents).to include(%q(trap 'rm -f "${cpflow_gem}"' EXIT))
      expect(contents).not_to include("default_cpflow_version")
    end

    it "exposes overridable cpflow and cpln-cli version inputs" do
      contents = setup_action_path.read
      expect(contents).to include("cpln_cli_version:")
      expect(contents).to include('default_cpln_cli_version="3.11.0"')
      expect(contents).to include("control_plane_flow_ref:")
      expect(reusable_staging_workflow_path.read).to include("cpln_cli_version: ${{ vars.CPLN_CLI_VERSION }}")
      expect(reusable_staging_workflow_path.read).to include("cpflow_version: ${{ vars.CPFLOW_VERSION }}")
    end

    # Issue #293: GitHub parses ${{ ... }} inside composite action `description:` fields
    # while loading the manifest, where `vars` is unavailable. Any literal expression
    # syntax there makes the entire action fail to load before workflow steps run.
    it "keeps GitHub expression syntax out of composite action metadata descriptions" do
      action_paths = Dir.glob(Cpflow.root_path.join(".github/actions/*/action.yml").to_s)
      expect(action_paths).not_to be_empty

      violations = action_paths.flat_map do |path|
        metadata = YAML.load_file(path, aliases: true)
        described = []
        described << ["description", metadata["description"]]
        (metadata["inputs"] || {}).each do |name, spec|
          described << ["inputs.#{name}.description", spec.is_a?(Hash) ? spec["description"] : nil]
        end
        (metadata["outputs"] || {}).each do |name, spec|
          described << ["outputs.#{name}.description", spec.is_a?(Hash) ? spec["description"] : nil]
        end
        described
          .select { |_key, value| value.is_a?(String) && value.include?("${{") }
          .map { |key, value| "#{path}: #{key} contains #{value.inspect}" }
      end

      expect(violations).to be_empty,
                            "Composite action descriptions must not embed GitHub expression syntax " \
                            "(see issue #293):\n#{violations.join("\n")}"
    end

    it "pins GitHub-owned actions to immutable Node 24-compatible releases" do
      contents = (generated_yaml_paths + shared_yaml_paths).map { |path| File.read(path) }.join("\n")

      expect(contents).to include("actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1")
      expect(contents).to include("actions/github-script@3a2844b7e9c422d3c10d287c895573f7108da1b3")
      expect(contents).not_to match(%r{actions/checkout@v\d+})
      expect(contents).not_to match(%r{actions/github-script@v\d+})
      expect(contents).not_to include("actions/checkout@v4")
      expect(contents).not_to include("actions/checkout@v5")
      expect(contents).not_to include("actions/github-script@v7")
    end

    it "keeps auditable release comments on generated production workflow action pins" do
      external_uses = promote_workflow_path.readlines.filter_map.with_index(1) do |line, line_number|
        match = line.match(/^\s*uses:\s*([^@\s#]+)@([^\s#]+)(?:\s+#\s*(\S.*))?\s*$/)
        [line_number, *match.captures] if match
      end
      violations = external_uses.reject do |_line_number, _repository, ref, version_comment|
        ref.match?(/\A[0-9a-f]{40}\z/) && version_comment&.match?(/\Av\d+\.\d+\.\d+\z/)
      end

      expect(external_uses.length).to eq(5)
      expect(violations).to be_empty,
                            "generated production external actions need SHA pins and release comments: #{violations}"
    end

    it "generates thin reusable-workflow wrappers for non-production flows" do
      contents = review_app_workflow_path.read
      default_ref = "v#{Cpflow::VERSION}"

      expect(contents).to include(
        "uses: shakacode/control-plane-flow/.github/workflows/cpflow-deploy-review-app.yml@#{default_ref}"
      )
      expect(contents).not_to include("control_plane_flow_ref:")
      expect(contents).not_to include("Keep the @ref in `uses:`")
      expect(contents).to include("CPLN_TOKEN_STAGING: ${{ secrets.CPLN_TOKEN_STAGING }}")
      expect(contents).to include("DOCKER_BUILD_SSH_KEY: ${{ secrets.DOCKER_BUILD_SSH_KEY }}")
      expect(contents).not_to include("secrets: inherit")
      expect(contents).not_to include("Create initial PR comment")
      expect(contents).not_to include("Build Docker image")
      expect(contents).not_to include("Deploy to Control Plane")
      expect(contents).to include("needs.deploy.outputs.image_built")
      expect(contents).to include("did not validate the Docker image")
    end

    it "explicitly updates selected wrappers and reports cpflow 6.0.0 local action copies without changing them" do
      old_ref = "v5.0.0"
      current_ref = "v#{Cpflow::VERSION}"

      File.write(review_app_workflow_path, review_app_workflow_path.read.gsub(current_ref, old_ref))
      write_vendored_action("cpflow-setup-environment", "name: Stale generated action\n")

      inside_dir(playground) do
        result = run_cpflow_command("update-github-actions", "--workflows", "cpflow-deploy-review-app.yml")

        expect(result[:status]).to eq(0)
        expect(result[:stdout]).to include("Updated cpflow GitHub Actions files for cpflow #{Cpflow::VERSION}.")
        expect(result[:stderr]).to include(
          "cpflow no longer generates or updates these local action copies:\n" \
          "- .github/actions/cpflow-setup-environment\n" \
          "A workflow pinned to cpflow 6.0.0 still runs them."
        )
      end

      expect(review_app_workflow_path.read).to include(
        "uses: shakacode/control-plane-flow/.github/workflows/cpflow-deploy-review-app.yml@#{current_ref}"
      )
      expect(generated_action_path("cpflow-setup-environment").read).to eq("name: Stale generated action\n")
    end

    # A wrapper still pinned to cpflow 6.0.0 runs these copies without naming them, so the
    # updater cannot prove a copy is unused and never deletes one.
    it "leaves local action copies in place when no workflow names them" do
      write_vendored_action("cpflow-setup-environment", "name: cpflow 6.0.0 action\n")
      write_vendored_action("cpflow-renamed-since", "name: cpflow 6.0.0 action\n")
      write_vendored_action("setup-node-cache", "name: Downstream action\n")

      inside_dir(playground) do
        result = run_cpflow_command("update-github-actions")

        expect(result[:status]).to eq(0)
        expect(result[:stderr]).to include("- .github/actions/cpflow-renamed-since\n")
        expect(result[:stderr]).not_to include("setup-node-cache")
      end

      expect(generated_action_path("cpflow-setup-environment").read).to eq("name: cpflow 6.0.0 action\n")
      expect(generated_action_path("setup-node-cache").read).to eq("name: Downstream action\n")
    end

    context "when workflows pin an older release than the installed gem" do
      let(:old_sha) { "4c1d987d66e3f9707d7628235ffdb0dfa6a5d266" }

      def pin_workflows(*args)
        _stdout, stderr, status = Open3.capture3(pin_cpflow_ref_path.to_s, *args)
        expect(status).to be_success, stderr
      end

      def update(*args)
        inside_dir(playground) { run_cpflow_command("update-github-actions", *args) }
      end

      def printed_arguments(output)
        output[/^\s+cpflow update-github-actions (--workflows .*)$/, 1].split
      end

      it "prints a command that brings every workflow up to date" do
        staging = staging_workflow_path.read.sub('["main", "master"]', '["develop"]')
        staging_workflow_path.write("#{staging}\nenv:\n  DAY: 2025-01-01\n  DISPLAY: :99\n")
        pin_workflows("--version", "v6.2.0", old_sha)

        output = update[:stderr]
        expect(output).to include("- cpflow-promote-staging-to-production.yml (6.2.0)")
        expect(output).to include("bin/pin-cpflow-github-ref --version v#{Cpflow::VERSION} COMMIT_SHA")
        result = update(*printed_arguments(output))

        expect(result[:status]).to eq(0)
        expect(result[:stderr]).to include("Replaced these workflows in full", "- cpflow-deploy-staging.yml")
        expect(result[:stderr]).not_to include("older cpflow")
        expect(Dir[playground.join(".github/workflows/*.yml")].map { |path| File.read(path) }.join)
          .not_to include(old_sha)
        expect(staging_workflow_path.read).to include('branches: ["develop"]')
        expect(update[:stderr]).to be_empty
      end

      it "names only the outdated workflows that exist and changes none of them" do
        staging_workflow_path.delete
        pin_workflows("v6.2.0")
        current = help_workflow_path.read.gsub("v6.2.0", "v#{Cpflow::VERSION}")
        help_workflow_path.write(current.gsub("@v#{Cpflow::VERSION}", "@#{old_sha} # v#{Cpflow::VERSION}"))
        before = generated_tree_snapshot
        output = update[:stderr]
        arguments = printed_arguments(output)

        expect(output).to include("That repins every `cpflow-*.yml` workflow")
        expect(arguments).to include("cpflow-deploy-review-app.yml")
        expect(arguments).not_to include("cpflow-deploy-staging.yml")
        expect(arguments).not_to include("cpflow-help-command.yml")
        expect(generated_tree_snapshot).to eq(before)
      end

      it "asks for the staging branch separately when it cannot infer one" do
        staging_workflow_path.write(staging_workflow_path.read.sub('["main", "master"]', '["develop", "hotfix"]'))
        pin_workflows("v6.2.0")
        arguments = printed_arguments(update[:stderr])

        expect(arguments).not_to include("cpflow-deploy-staging.yml")
        expect(update(*arguments)[:status]).to eq(0)
        expect(staging_workflow_path.read).to include('["develop", "hotfix"]')

        staging_arguments = printed_arguments(update[:stderr])

        expect(staging_arguments).to eq(%w[--workflows cpflow-deploy-staging.yml --staging-branch])
        expect(update(*staging_arguments)[:status]).not_to eq(0)
        expect(update(*staging_arguments, "develop")[:status]).to eq(0)
        expect(update[:stderr]).to be_empty
      end

      it "still reports other workflows when the staging workflow is not valid YAML" do
        pin_workflows("v6.2.0")
        staging_workflow_path.write("on: [unbalanced\n")

        result = update

        expect(result[:status]).to eq(0)
        expect(result[:stderr]).to include("- cpflow-deploy-review-app.yml (6.2.0)")
        expect(result[:stderr]).to include("check them by hand: cpflow-deploy-staging.yml.")
        expect(printed_arguments(result[:stderr])).not_to include("cpflow-deploy-staging.yml")
      end

      it "prints a command that wins over a ref override saved in .env" do
        pin_workflows("v6.2.0")
        playground.join(".env").write("CPFLOW_GITHUB_ACTIONS_REF=v6.2.0\n")
        cpflow = "ruby #{Cpflow.root_path.join('bin/cpflow').to_s.shellescape}"
        plain_update = "#{cpflow} update-github-actions"

        output, = Open3.capture2e(plain_update, chdir: playground.to_s)
        printed = output[/^  (CPFLOW_GITHUB_ACTIONS_REF=\S+ cpflow update-github-actions .*)$/, 1]
        _output, status = Open3.capture2e(printed.sub(" cpflow ", " #{cpflow} "), chdir: playground.to_s)

        expect(status).to be_success
        expect(Open3.capture2e(plain_update, chdir: playground.to_s).first).not_to include("older cpflow")
      end

      it "warns in the generated validator without failing it" do
        %w[Gemfile bin/rails config/application.rb config.ru].each do |path|
          FileUtils.mkdir_p(playground.join(path).dirname)
          playground.join(path).write("")
        end
        playground.join(".ruby-version").write("3.4.6\n")
        playground.join("Dockerfile").write("FROM ruby:3.4.6\n")
        pin_workflows("--version", "v6.2.0", old_sha)
        command = ["ruby", Cpflow.root_path.join("bin/cpflow").to_s]
        stdout, stderr, status = with_stubbed_actionlint do |env|
          Open3.capture3(env, test_cpflow_flow_path.to_s, *command)
        end

        expect(status).to be_success, "#{stdout}\n#{stderr}"
        expect(stdout).to include("[WARN] Workflows older than the installed cpflow #{Cpflow::VERSION}")
      end
    end

    it "says nothing about local action copies when none exist" do
      inside_dir(playground) do
        result = run_cpflow_command("update-github-actions")

        expect(result[:stderr]).not_to include("local action copies")
      end
    end

    it "preserves an existing custom staging branch while updating generated wrappers" do
      inside_dir(playground) do
        run_cpflow_command!("generate-github-actions", "--force", "--staging-branch", "develop")
        result = run_cpflow_command("update-github-actions")

        expect(result[:status]).to eq(0)
      end

      expect(staging_workflow_path.read).to include('branches: ["develop"]')
      expect(staging_workflow_path.read).to include('staging_app_branch_default: "develop"')
    end

    it "preserves the existing default branch list during update" do
      staging_workflow_path.write(
        staging_workflow_path.read.gsub('branches: ["main", "master"]', 'branches: ["master", "main"]')
      )

      inside_dir(playground) do
        result = run_cpflow_command("update-github-actions")

        expect(result[:status]).to eq(0)
        expect(result[:stderr]).not_to include("multiple custom push branches")
      end

      expect(staging_workflow_path.read).to include('branches: ["master", "main"]')
      expect(staging_workflow_path.read).to include('staging_app_branch_default: ""')
    end

    it "preserves an empty staging workflow instead of creating deployment triggers" do
      staging_workflow_path.write("")

      inside_dir(playground) do
        result = run_cpflow_command("update-github-actions")

        expect(result[:status]).to eq(0)
      end

      expect(staging_workflow_path.read).to eq("")
    end

    it "generates local helpers for pinning and validating cpflow workflow refs" do
      expect(pin_cpflow_ref_path.read).to include("Use a full 40-character commit SHA")
      expect(pin_cpflow_ref_path.read).to include("production")
      expect(pin_cpflow_ref_path.read).to include("control_plane_flow_ref:")
      expect(pin_cpflow_ref_path.read).to include("Pathname.new(path).relative_path_from(root).to_s")
      expect(test_cpflow_flow_path.read).to include("cpflow github-flow-readiness")
      expect(test_cpflow_flow_path.read).to include(
        "passes obsolete control_plane_flow_ref"
      )
      expect(test_cpflow_flow_path.read).to include("uses secrets: inherit")
      expect(test_cpflow_flow_path.read).to include("must not call the cross-repo production reusable workflow")
      expect(test_cpflow_flow_path.read).to include("must run as a normal caller-repo job")
      expect(test_cpflow_flow_path.read).to include("promote-to-production job is missing")
      expect(test_cpflow_flow_path.read).to include("must declare environment: production")
      expect(test_cpflow_flow_path.read).to include("EXPECTED_CPFLOW_CHECKOUT_ACTION")
      expect(test_cpflow_flow_path.read).to include("must check out")
      expect(test_cpflow_flow_path.read).to include("must pin the Checkout control-plane-flow actions step")
      expect(test_cpflow_flow_path.read).to include(
        "shakacode/control-plane-flow/.github/workflows/cpflow-promote-staging-to-production.yml@vX.Y.Z"
      )
      expect(test_cpflow_flow_path.read).to include("cpflow workflow wrappers use multiple upstream refs")
      expect(test_cpflow_flow_path.read).to include("workflow_(ref|sha|repository|file_path)")
    end

    it "prints the pin helper help successfully" do
      statuses = %w[-h --help].map do |help_flag|
        Open3.capture3(pin_cpflow_ref_path.to_s, help_flag).last
      end

      expect(statuses).to all(be_success)
    end

    it "preserves HiChee deployment ownership and custom validation through a legacy migration" do
      staging_workflow_path.delete
      promote_workflow_path.delete
      review_app_workflow_path.write(review_app_workflow_path.read.sub("on:\n", "on:\n  # downstream trigger policy\n"))
      workflows = Dir[playground.join(".github/workflows/*")].to_h { |path| [path, File.read(path)] }
      custom_checks = "#!/bin/bash\nprintf '%s\\n' \"$@\"\nexit 42\n"
      test_cpflow_flow_path.write(custom_checks)
      write_vendored_action("cpflow-setup-environment", "name: Legacy 5.3 action\n")

      inside_dir(playground) do
        result = run_cpflow_command("update-github-actions")
        expect(result[:status]).not_to eq(0)
        expect(result[:stderr]).to include("No files were updated")
      end
      expect(generated_action_path("cpflow-setup-environment").read).to eq("name: Legacy 5.3 action\n")
      expect(test_cpflow_flow_path.read).to eq(custom_checks)

      custom_path = playground.join("bin/test-cpflow-github-flow-custom")
      test_cpflow_flow_path.rename(custom_path)
      inside_dir(playground) { run_cpflow_command!("update-github-actions") }
      snapshot = generated_tree_snapshot
      inside_dir(playground) { run_cpflow_command!("update-github-actions") }

      expect(generated_tree_snapshot).to eq(snapshot)
      expect(custom_path.read).to eq(custom_checks)
      workflows.each { |path, contents| expect(File.read(path)).to eq(contents) }
      expect(staging_workflow_path).not_to exist
      expect(promote_workflow_path).not_to exist
      expect(generated_action_path("cpflow-setup-environment").read).to eq("name: Legacy 5.3 action\n")

      with_stubbed_actionlint do |env|
        stdout, stderr, status = Open3.capture3(env, test_cpflow_flow_path.to_s, "/usr/bin/true",
                                                "argument with spaces")

        expect(status.exitstatus).to eq(42), "#{stdout}\n#{stderr}"
        expect(stdout).to include("downstream cpflow GitHub flow checks\n/usr/bin/true\nargument with spaces\n")
      end
    end

    it "rejects a nonexecutable custom extension" do
      playground.join("bin/test-cpflow-github-flow-custom").write("#!/bin/bash\nexit 0\n")

      with_stubbed_actionlint do |env|
        _stdout, stderr, status = Open3.capture3(env, test_cpflow_flow_path.to_s, "/usr/bin/true")

        expect(status).not_to be_success
        expect(stderr).to include("Custom validator must be an executable file")
      end
    end

    it "preserves caller-owned promotion hooks when generating and updating promotion" do
      hook_root = playground.join(".github/cpflow-hooks")
      hooks = {
        hook_root.join("promote-pre-deploy/action.yml") => "name: Pre-deploy\n",
        hook_root.join("promote-post-deploy/action.yaml") => "name: Post-deploy\n"
      }
      hooks.each do |path, contents|
        FileUtils.mkdir_p(path.dirname)
        path.write(contents)
      end

      inside_dir(playground) do
        run_cpflow_command!("generate-github-actions", "--force")
        expect(hooks.keys.to_h { |path| [path, path.read] }).to eq(hooks)

        run_cpflow_command!("update-github-actions", "--workflows", "cpflow-promote-staging-to-production.yml")
      end

      files = Dir.glob(hook_root.join("**/*")).select { |path| File.file?(path) }
      expect(files).to match_array(hooks.keys.map(&:to_s))
      expect(hooks.keys.to_h { |path| [path, path.read] }).to eq(hooks)
    end

    it "validates both supported promotion hook manifest names" do
      playground.join("action.yml").write(<<~YAML)
        name: App action
        description: Shared app check
        runs:
          using: composite
          steps:
            - shell: bash
              run: "true"
      YAML
      %w[promote-pre-deploy/action.yml promote-post-deploy/action.yaml].each do |relative_path|
        path = playground.join(".github/cpflow-hooks", relative_path)
        FileUtils.mkdir_p(path.dirname)
        path.write(<<~YAML)
          name: Production check
          description: Run a production check
          runs:
            using: composite
            steps:
              - shell: bash
                run: "true"
              - uses: ./.github/actions/example-check
              - uses: ./
        YAML
      end

      with_stubbed_actionlint do |env|
        stdout, stderr, status = Open3.capture3(env, test_cpflow_flow_path.to_s, "/usr/bin/true")
        expect(status).to be_success, "#{stdout}\n#{stderr}"
        expect(stdout).to include(
          "parsed .github/cpflow-hooks/promote-pre-deploy/action.yml",
          "parsed .github/cpflow-hooks/promote-post-deploy/action.yaml"
        )
      end
    end

    {
      "an unrecognized hook directory" => ["promote-smoke-test", nil],
      "a missing hook manifest" => ["promote-pre-deploy", nil],
      "a malformed hook manifest" => ["promote-post-deploy", "name: [unclosed\n"],
      "an incomplete composite manifest" => [
        "promote-pre-deploy", "name: Hook\ndescription: Check production\nruns:\n  using: composite\n"
      ]
    }.each do |label, (name, contents)|
      it "rejects #{label}" do
        hook = playground.join(".github/cpflow-hooks", name)
        FileUtils.mkdir_p(hook)
        hook.join("action.yml").write(contents) if contents

        with_stubbed_actionlint do |env|
          _stdout, stderr, status = Open3.capture3(env, test_cpflow_flow_path.to_s, "/usr/bin/true")
          expect(status).not_to be_success
          expect(stderr).to include(".github/cpflow-hooks/#{name}")
        end
      end
    end

    it "adds only the explicitly selected staging workflow with the chosen branch" do
      staging_workflow_path.delete
      promote_workflow_path.delete

      inside_dir(playground) do
        run_cpflow_command!("update-github-actions", "--workflows", "cpflow-deploy-staging.yml", "--staging-branch",
                            "develop")
      end

      expect(staging_workflow_path.read).to include('branches: ["develop"]')
      expect(promote_workflow_path).not_to exist
    end

    it "rejects a missing workflow option value before modifying the installation" do
      snapshot = generated_tree_snapshot

      inside_dir(playground) do
        result = run_cpflow_command("update-github-actions", "--workflows")
        expect(result[:status]).not_to eq(0)
      end

      expect(generated_tree_snapshot).to eq(snapshot)
    end

    it "annotates every SHA pin, replaces stale comments, and is idempotent" do
      sha = "a" * 40
      stdout, stderr, status = Open3.capture3(pin_cpflow_ref_path.to_s, sha, "--version", "v6.0.0.rc.0")

      expect(status).to be_success, "#{stdout}\n#{stderr}"
      expect(review_app_workflow_path.read).to include("@#{sha} # v6.0.0.rc.0")
      expect(promote_workflow_path.read).to include("ref: #{sha} # v6.0.0.rc.0")
      expect(promote_workflow_path.read).to include("cpflow-promote-staging-to-production.yml@#{sha} # v6.0.0.rc.0")
      snapshot = generated_tree_snapshot
      expect(Open3.capture3(pin_cpflow_ref_path.to_s, "--version", "v6.0.0.rc.0", sha).last).to be_success
      expect(generated_tree_snapshot).to eq(snapshot)

      expect(Open3.capture3(pin_cpflow_ref_path.to_s, "--version", "v6.0.0.rc.1", "b" * 40).last).to be_success
      expect(review_app_workflow_path.read).to include("@#{'b' * 40} # v6.0.0.rc.1")
      expect(review_app_workflow_path.read).not_to include("v6.0.0.rc.0")
    end

    [["a" * 40], ["--version"], ["--version", "--allow-moving-ref", "main"], ["--unknown"], ["main"]].each do |args|
      it "rejects invalid pin arguments #{args.inspect} without writing" do
        snapshot = generated_tree_snapshot

        _stdout, stderr, status = Open3.capture3(pin_cpflow_ref_path.to_s, *args)

        expect(status).not_to be_success
        expect(stderr).not_to be_empty
        expect(generated_tree_snapshot).to eq(snapshot)
      end
    end

    # Issue #515: minimal containers and cron jobs run without a UTF-8 locale.
    it "pins workflows containing non-ASCII characters without a UTF-8 locale" do
      review_app_workflow_path.write("#{review_app_workflow_path.read}# Café ✅\n", encoding: "UTF-8")
      sha = "a" * 40

      stdout, stderr, status = Open3.capture3({ "LC_ALL" => "C", "LANG" => "C" }, pin_cpflow_ref_path.to_s, sha,
                                              "--version", "v6.0.0")

      expect(status).to be_success, "#{stdout}\n#{stderr}"
      workflows = Dir[playground.join(".github/workflows/cpflow-*.yml")]
      expect(workflows).not_to be_empty
      workflows.each { |path| expect(File.read(path, encoding: "UTF-8")).to include("@#{sha}") }
    end

    it "writes no workflow when one of them cannot be updated" do
      playground.join(".github/workflows/cpflow-zz-invalid.yml").binwrite(
        "uses: shakacode/control-plane-flow/.github/workflows/foo.yml@v1\n# \xFF\n".b
      )
      snapshot = generated_tree_snapshot

      _stdout, stderr, status = Open3.capture3(pin_cpflow_ref_path.to_s, "a" * 40, "--version", "v6.0.0")

      expect(status).not_to be_success
      expect(stderr).to include("invalid byte sequence")
      expect(generated_tree_snapshot).to eq(snapshot)
    end

    it "writes no workflow when a workflow filename is not valid UTF-8" do
      # Sorts first, so the old write-then-name loop wrote it before failing on its name.
      begin
        playground.join(".github/workflows/cpflow-a\xFF.yml".b).write(
          "uses: shakacode/control-plane-flow/.github/workflows/foo.yml@v1\n"
        )
      rescue Errno::EILSEQ
        skip "This filesystem rejects filenames that are not valid UTF-8, such as on macOS APFS."
      end
      snapshot = generated_tree_snapshot

      _stdout, stderr, status = Open3.capture3(pin_cpflow_ref_path.to_s, "a" * 40, "--version", "v6.0.0")

      expect(status).not_to be_success
      expect(stderr).to include("invalid byte sequence")
      expect(generated_tree_snapshot).to eq(snapshot)
    end

    it "keeps tag and explicit moving-ref compatibility" do
      expect(Open3.capture3(pin_cpflow_ref_path.to_s, "v6.0.0.rc.0").last).to be_success
      expect(Open3.capture3(pin_cpflow_ref_path.to_s, "--allow-moving-ref", "feature/test").last).to be_success
      expect(review_app_workflow_path.read).to include("@feature/test")
    end

    it "accepts the older string form of the production environment and rejects another name" do
      current = promote_workflow_path.read
      promote_workflow_path.write(current.sub(/environment:\n      name: production\n      url: .*\n/,
                                              "environment: production\n"))
      with_stubbed_actionlint do |env|
        stdout, stderr, status = Open3.capture3(env, test_cpflow_flow_path.to_s, "/usr/bin/true")
        expect(status).to be_success, "#{stdout}\n#{stderr}"
      end

      promote_workflow_path.write(current.sub("name: production", "name: staging"))
      stdout, stderr, status = Open3.capture3(test_cpflow_flow_path.to_s, "/usr/bin/true")
      expect(status).not_to be_success
      expect("#{stdout}\n#{stderr}").to include("must declare environment: production")
    end

    it "rejects a workflow that still references a local action copy that is not checked in" do
      promote_workflow_path.write(
        promote_workflow_path.read.gsub("uses: ./.cpflow/.github/actions/", "uses: ./.github/actions/")
      )

      stdout, stderr, status = Open3.capture3(test_cpflow_flow_path.to_s, "/usr/bin/true")

      expect(status).not_to be_success
      expect("#{stdout}\n#{stderr}").to include(
        ".github/workflows/cpflow-promote-staging-to-production.yml references missing local action " \
        ".github/actions/cpflow-setup-environment"
      )
    end

    it "rejects a job that uses a cpflow action before checking out .cpflow" do
      promote_workflow_path.write(
        promote_workflow_path.read.sub("          path: .cpflow\n", "          path: .cpflow-moved\n")
      )

      stdout, stderr, status = Open3.capture3(test_cpflow_flow_path.to_s, "/usr/bin/true")

      expect(status).not_to be_success
      expect("#{stdout}\n#{stderr}").to include(
        ".github/workflows/cpflow-promote-staging-to-production.yml:preview-promotion must check out a pinned ref " \
        "into .cpflow before its first cpflow action"
      )
    end

    it "rejects generated local action references that escape the canonical action directory" do
      external_action = Pathname.new(Dir.mktmpdir("cpflow-external-action", playground.parent.to_s))
      external_action.join("action.yml").write(<<~YAML)
        name: External action
        runs:
          using: composite
          steps:
            - shell: bash
              run: "true"
      YAML
      traversal_ref = "./.cpflow/.github/actions/cpflow-setup-environment/../../../../../#{external_action.basename}"
      promote_workflow_path.write(
        promote_workflow_path.read.sub("./.cpflow/.github/actions/cpflow-setup-environment", traversal_ref)
      )

      stdout, stderr, status = Open3.capture3(test_cpflow_flow_path.to_s, "/usr/bin/true")

      expect(status).not_to be_success
      expect("#{stdout}\n#{stderr}").to include(
        ".github/workflows/cpflow-promote-staging-to-production.yml has invalid generated local action " \
        "reference #{traversal_ref}"
      )
    ensure
      FileUtils.remove_entry(external_action.to_s) if external_action&.exist?
    end

    it "ignores local actions outside the generated cpflow namespace" do
      unrelated_action = playground.join(".github/actions/setup-node-cache")
      unrelated_action.mkpath
      unrelated_action.join("action.yml").write(<<~YAML)
        name: Setup node cache
        runs:
          using: composite
          steps:
            - shell: bash
              run: "true"
      YAML
      playground.join(".github/workflows/custom.yml").write(<<~YAML)
        jobs:
          test:
            runs-on: ubuntu-latest
            steps:
              - uses: ./.github/actions/setup-node-cache
      YAML

      Dir.mktmpdir("cpflow-actionlint") do |tmpdir|
        actionlint = Pathname.new(tmpdir).join("actionlint")
        actionlint.write("#!/bin/sh\nexit 0\n")
        FileUtils.chmod(0o755, actionlint)
        env = {
          "PATH" => "#{tmpdir}:#{ENV.fetch('PATH')}",
          "BASH_ENV" => "/dev/null",
          "ENV" => "/dev/null"
        }

        stdout, stderr, status = Open3.capture3(env, test_cpflow_flow_path.to_s, "/usr/bin/true")

        expect(status).to be_success, "#{stdout}\n#{stderr}"
        expect(stdout).to include("all cpflow action references use the pinned checkout or a checked-in descriptor")
      end
    end

    it "handles recursive YAML aliases while validating generated local action references" do
      playground.join(".github/workflows/recursive-alias.yml").write(<<~YAML)
        metadata:
          loop: &loop
            - *loop
      YAML

      Dir.mktmpdir("cpflow-actionlint") do |tmpdir|
        actionlint = Pathname.new(tmpdir).join("actionlint")
        actionlint.write("#!/bin/sh\nexit 0\n")
        FileUtils.chmod(0o755, actionlint)
        env = {
          "PATH" => "#{tmpdir}:#{ENV.fetch('PATH')}",
          "BASH_ENV" => "/dev/null",
          "ENV" => "/dev/null"
        }

        stdout, stderr, status = Open3.capture3(env, test_cpflow_flow_path.to_s, "/usr/bin/true")

        expect(status).to be_success, "#{stdout}\n#{stderr}"
        expect(stdout).to include("all cpflow action references use the pinned checkout or a checked-in descriptor")
      end
    end

    it "passes setup action versions through env before using them in shell commands" do
      contents = setup_action_path.read

      expect(contents).to include("CONTROL_PLANE_FLOW_REF: ${{ inputs.control_plane_flow_ref }}")
      expect(contents).to include("CPLN_CLI_VERSION: ${{ inputs.cpln_cli_version }}")
      expect(contents).to include("CPFLOW_VERSION: ${{ inputs.cpflow_version }}")
      expect(contents).to include("normalize_version")
      expect(contents).to include("verify_release_ref_matches_checkout")
      expect(contents).to include("git ls-remote --tags")
      expect(contents).to include("timeout 20 git ls-remote")
      expect(contents).to include("is_rubygems_version")
      expect(contents).to include("extract_ref_name")
      expect(contents).to include("CPFLOW_VERSION must be a RubyGems version usable by 'gem install cpflow -v'")
      expect(contents).to include("validate_cpflow_version_pin")
      expect(contents).to include("CPFLOW_VERSION must match the control-plane-flow reusable workflow tag")
      expect(contents).to include("CPFLOW_VERSION can only be used when the control-plane-flow reusable workflow")
      expect(contents).to include("Use the real release tag ref, not a moving branch")
      expect(contents).to include("outbound HTTPS access to GitHub")
      expect(contents).not_to include("normalized CPFLOW_VERSION=${actual_version:-<unrecognized>}")
      expect(contents).to include("Dependabot proposes action updates")
      expect(contents).to include("pinned to the release commit")
      expect(contents).to include('default_ruby_version="3.2"')
      expect(contents).to include("minimum-supported Ruby advances")
      expect(contents).to include("ruby-version: ${{ steps.ruby-version.outputs.ruby_version }}")
      expect(contents).to include("${working_directory}/mise.toml")
      expect(contents).to include("${working_directory}/.mise.toml")
      expect(contents).to include("working-directory: ${{ inputs.working_directory }}")
      expect(contents).to include(
        'grep -Eq "^[[:space:]]*ruby[[:space:]]*(\(|file:|[\'\"])" "${working_directory}/Gemfile"'
      )
      expect(contents).to include('grep -Eq "^[[:space:]]*ruby[[:space:]]+" "${working_directory}/.tool-versions"')
      expect(contents).to include('npm_global_prefix="${HOME}/.npm-global"')
      expect(contents).to include('echo "${npm_global_prefix}/bin" >> "$GITHUB_PATH"')
      expect(contents).to include(
        'npm install --global --prefix "${npm_global_prefix}" "@controlplane/cli@${CPLN_CLI_VERSION}"'
      )
      expect(contents).not_to include("sudo npm install")
      expect(contents).to include('if [[ -n "${CPFLOW_VERSION}" ]]; then')
      expect(contents).to include('gem install cpflow -v "${CPFLOW_VERSION}" --no-document')
      expect(contents).to include("gem build cpflow.gemspec --output")
      expect(contents).to include('delim="CPLN_TOKEN_DELIM_$(openssl rand -hex 8)"')
      expect(contents).not_to include("__CPFLOW_CPLN_TOKEN__")
      expect(contents).not_to include(
        "npm install -g @controlplane/cli@${{ inputs.cpln_cli_version }}"
      )
      expect(contents).not_to include("gem install cpflow -v ${{ inputs.cpflow_version }}")
    end

    it "lets reusable workflows derive their own upstream checkout and gem/ref validation ref" do
      # This validates checked-in reusable workflows, not generated app wrappers.
      Dir.glob(Cpflow.root_path.join(".github/workflows/cpflow-*.yml").to_s).each do |path|
        workflow = YAML.load_file(path, aliases: true)
        workflow_on = workflow["on"] || workflow[true]

        expect(workflow_on).to have_key("workflow_call"), "#{path} must declare a workflow_call trigger"

        workflow_call = workflow_on.fetch("workflow_call") || {}
        workflow_inputs = workflow_call.fetch("inputs", {})

        expect(workflow_inputs).not_to(
          have_key("control_plane_flow_ref"),
          "#{path} must not require downstream wrappers to pass control_plane_flow_ref"
        )

        workflow_name = File.basename(path)
        requires_cpflow_source = !%w[cpflow-help-command.yml cpflow-review-app-help.yml].include?(workflow_name)
        saw_cpflow_checkout = false
        saw_setup_environment = false

        workflow.fetch("jobs").each_value do |job|
          # Job-level `uses:` entries call reusable workflows; they cannot call composite actions directly.
          Array(job["steps"]).each do |step|
            if step["uses"] == "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1" &&
               step.dig("with", "path") == ".cpflow"
              saw_cpflow_checkout = true
              expect(step.fetch("with")).to include(
                "repository" => "${{ job.workflow_repository }}",
                "ref" => "${{ job.workflow_sha }}"
              ), "#{path} cpflow checkout must use the called workflow source"
            end

            next unless step["uses"] == "./.cpflow/.github/actions/cpflow-setup-environment"

            saw_setup_environment = true
            expect(step.fetch("with")).to include(
              "control_plane_flow_ref" => "${{ job.workflow_ref }}"
            ), "#{path} setup action call must pass job.workflow_ref"
          end
        end

        if requires_cpflow_source
          expect(saw_cpflow_checkout).to be(true), "#{path} must checkout .cpflow from the called workflow source"
          expect(saw_setup_environment).to be(true), "#{path} must invoke cpflow-setup-environment"
        end
      end
    end

    it "exposes Docker build action inputs" do
      contents = build_action_path.read
      expect(contents).to include("docker_build_extra_args:")
      expect(contents).to include("docker_build_ssh_key:")
      expect(contents).to include("docker_build_ssh_known_hosts:")
    end

    it "documents the docker_build_extra_args usage and validates tokens" do
      contents = build_action_path.read
      expect(contents).to include("--build-arg=FOO=bar")
      expect(contents).to include('docker_build_args+=("--ssh=default")')
      expect(contents).to include(
        "docker_build_extra_args entries must be single docker-build tokens."
      )
    end

    it "registers SSH key cleanup before validating extra Docker build args" do
      contents = build_action_path.read

      expect(contents).to include("cleanup_build_ssh()")
      expect(contents.index("cleanup_build_ssh()")).to be < contents.index("trap cleanup_build_ssh EXIT")
      expect(contents.index("trap cleanup_build_ssh EXIT")).to be < contents.index('cd "${WORKING_DIRECTORY}"')
      expect(contents.index("trap cleanup_build_ssh EXIT")).to be < contents.index(
        'if [[ -n "${DOCKER_BUILD_EXTRA_ARGS}" ]]'
      )
    end

    it "never persists the SSH private key between composite steps and always cleans build state" do
      action = YAML.safe_load(build_action_path.read)
      contents = build_action_path.read
      cleanup_step = action.fetch("runs").fetch("steps").find do |step|
        step["name"] == "Clean up SSH build state"
      end

      expect(contents).not_to include("cpflow_build_key")
      expect(contents).to include('printf \'%s\n\' "${DOCKER_BUILD_SSH_KEY}" | ssh-add -')
      expect(cleanup_step.fetch("if")).to include("always()")
      expect(contents).not_to include("GITHUB_ENV")
      expect(cleanup_step.fetch("env")).to include(
        "CPFLOW_BUILD_SSH_PREPPED" => "${{ steps.prepare-build-ssh.outputs.prepared }}"
      )
    end

    it "pins the default SSH known_hosts entries without ssh-keyscan" do
      contents = build_action_path.read
      expect(contents).to include('printf \'%s\n\' "${DOCKER_BUILD_SSH_KNOWN_HOSTS}"')
      expect(contents).not_to include("ssh-keyscan")
      expect(contents).to include("github.com ssh-ed25519")
    end

    it "preserves and restores a pre-existing SSH known_hosts file" do
      contents = build_action_path.read
      expect(contents).to include('cp -p -- "${HOME}/.ssh/known_hosts" "${known_hosts_backup}"')
      expect(contents).to include("Refusing to replace symlinked SSH known_hosts.")
      expect(contents).to include("If no build is currently running on this runner, restore or remove that backup")
      expect(contents).to include(
        'mv -f -- "${HOME}/.ssh/cpflow_known_hosts_backup" "${HOME}/.ssh/known_hosts"'
      )
    end

    it "restores SSH files when the build exits or fails before starting ssh-agent" do
      action = YAML.safe_load(build_action_path.read)
      prepare_script = action.fetch("runs").fetch("steps")
                             .find { |step| step["name"] == "Prepare SSH agent for Docker build" }
                             .fetch("run")
      build_script = action.fetch("runs").fetch("steps").find do |step|
        step["name"] == "Build Docker image"
      end.fetch("run")

      [
        { "DOCKER_BUILD_EXTRA_ARGS" => "--build-arg BAD", "WORKING_DIRECTORY" => ".", "success" => false },
        { "DOCKER_BUILD_EXTRA_ARGS" => "", "WORKING_DIRECTORY" => "missing-directory", "success" => false },
        { "DOCKER_BUILD_EXTRA_ARGS" => "", "WORKING_DIRECTORY" => ".", "success" => true }
      ].each do |scenario|
        Dir.mktmpdir("cpflow-ssh-cleanup") do |home|
          ssh_dir = Pathname(home).join(".ssh")
          ssh_dir.mkpath
          known_hosts = ssh_dir.join("known_hosts")
          known_hosts.write("original-host-key\n")
          fake_bin = Pathname(home).join("bin")
          fake_bin.mkpath
          %w[cpflow ssh-add].each do |command|
            fake_bin.join(command).write("#!/bin/sh\nexit 0\n")
            fake_bin.join(command).chmod(0o755)
          end
          fake_bin.join("ssh-agent").write(<<~SH)
            #!/bin/sh
            if [ "${1:-}" = "-s" ]; then
              echo 'SSH_AUTH_SOCK=/tmp/cpflow-test-agent.sock; export SSH_AUTH_SOCK;'
              echo 'SSH_AGENT_PID=123; export SSH_AGENT_PID;'
            fi
            exit 0
          SH
          fake_bin.join("ssh-agent").chmod(0o755)

          prepare_env = {
            "HOME" => home,
            "GITHUB_OUTPUT" => Pathname(home).join("github-output").to_s,
            "PATH" => "#{fake_bin}:#{ENV.fetch('PATH')}",
            "DOCKER_BUILD_SSH_KEY" => "test-private-key",
            "DOCKER_BUILD_SSH_KNOWN_HOSTS" => "replacement-host-key"
          }
          expect(Open3.capture3(prepare_env, "bash", "-c", prepare_script).last).to be_success
          step_outputs = File.readlines(prepare_env.fetch("GITHUB_OUTPUT"), chomp: true).to_h do |line|
            line.split("=", 2)
          end
          persisted_env = {
            "CPFLOW_BUILD_SSH_PREPPED" => step_outputs.fetch("prepared"),
            "CPFLOW_KNOWN_HOSTS_HAD_ORIGINAL" => step_outputs.fetch("known_hosts_had_original"),
            "SSH_AUTH_SOCK" => step_outputs.fetch("ssh_auth_sock"),
            "SSH_AGENT_PID" => step_outputs.fetch("ssh_agent_pid")
          }

          build_env = {
            "HOME" => home,
            "APP_NAME" => "test-app",
            "COMMIT_SHA" => "a" * 40,
            "CONTROL_PLANE_ORG" => "test-org",
            "PR_NUMBER" => "",
            "PATH" => "#{fake_bin}:#{ENV.fetch('PATH')}",
            **persisted_env,
            **scenario.except("success")
          }
          status = Open3.capture3(build_env, "bash", "-c", build_script).last
          expect(status.success?).to eq(scenario.fetch("success"))
          expect(known_hosts.read).to eq("original-host-key\n")
          expect(ssh_dir.join("cpflow_known_hosts_backup")).not_to exist
          expect(ssh_dir.join("cpflow_build_key")).not_to exist
        end
      end
    end

    it "restores SSH known_hosts when preparation fails after replacement" do
      action = YAML.safe_load(build_action_path.read)
      prepare_script = action.fetch("runs").fetch("steps")
                             .find { |step| step["name"] == "Prepare SSH agent for Docker build" }
                             .fetch("run")

      Dir.mktmpdir("cpflow-ssh-prep-failure") do |home|
        ssh_dir = Pathname(home).join(".ssh")
        ssh_dir.mkpath
        known_hosts = ssh_dir.join("known_hosts")
        known_hosts.write("original-host-key\n")
        fake_bin = Pathname(home).join("bin")
        fake_bin.mkpath
        fake_bin.join("ssh-agent").write(<<~SH)
          #!/bin/sh
          if [ "${1:-}" = "-s" ]; then
            echo 'SSH_AUTH_SOCK=/tmp/cpflow-test-agent.sock; export SSH_AUTH_SOCK;'
            echo 'SSH_AGENT_PID=123; export SSH_AGENT_PID;'
          fi
          exit 0
        SH
        fake_bin.join("ssh-agent").chmod(0o755)
        fake_bin.join("ssh-add").write("#!/bin/sh\nexit 1\n")
        fake_bin.join("ssh-add").chmod(0o755)

        env = {
          "HOME" => home,
          "GITHUB_OUTPUT" => Pathname(home).join("github-output").to_s,
          "PATH" => "#{fake_bin}:#{ENV.fetch('PATH')}",
          "DOCKER_BUILD_SSH_KEY" => "test-private-key",
          "DOCKER_BUILD_SSH_KNOWN_HOSTS" => "replacement-host-key"
        }
        expect(Open3.capture3(env, "bash", "-c", prepare_script).last).not_to be_success
        expect(known_hosts.read).to eq("original-host-key\n")
        expect(ssh_dir.join("cpflow_known_hosts_backup")).not_to exist
      end
    end

    it "does not restore a partial SSH known_hosts backup when copying fails" do
      action = YAML.safe_load(build_action_path.read)
      prepare_script = action.fetch("runs").fetch("steps")
                             .find { |step| step["name"] == "Prepare SSH agent for Docker build" }
                             .fetch("run")

      Dir.mktmpdir("cpflow-ssh-backup-failure") do |home|
        ssh_dir = Pathname(home).join(".ssh")
        ssh_dir.mkpath
        known_hosts = ssh_dir.join("known_hosts")
        known_hosts.write("original-host-key\n")
        fake_bin = Pathname(home).join("bin")
        fake_bin.mkpath
        fake_bin.join("cp").write(<<~SH)
          #!/bin/sh
          printf 'partial' > "$4"
          exit 1
        SH
        fake_bin.join("cp").chmod(0o755)

        env = {
          "HOME" => home,
          "GITHUB_OUTPUT" => Pathname(home).join("github-output").to_s,
          "PATH" => "#{fake_bin}:#{ENV.fetch('PATH')}",
          "DOCKER_BUILD_SSH_KEY" => "test-private-key",
          "DOCKER_BUILD_SSH_KNOWN_HOSTS" => "replacement-host-key"
        }
        expect(Open3.capture3(env, "bash", "-c", prepare_script).last).not_to be_success
        expect(known_hosts.read).to eq("original-host-key\n")
        expect(ssh_dir.join("cpflow_known_hosts_backup")).not_to exist
      end
    end

    it "cleans SSH state if execution stops between preparation and build" do
      action = YAML.safe_load(build_action_path.read)
      steps = action.fetch("runs").fetch("steps")
      prepare_script = steps.find { |step| step["name"] == "Prepare SSH agent for Docker build" }.fetch("run")
      cleanup_script = steps.find { |step| step["name"] == "Clean up SSH build state" }.fetch("run")

      Dir.mktmpdir("cpflow-ssh-between-steps") do |home|
        ssh_dir = Pathname(home).join(".ssh")
        ssh_dir.mkpath
        known_hosts = ssh_dir.join("known_hosts")
        known_hosts.write("original-host-key\n")
        fake_bin = Pathname(home).join("bin")
        fake_bin.mkpath
        fake_bin.join("ssh-agent").write(<<~SH)
          #!/bin/sh
          if [ "${1:-}" = "-s" ]; then
            echo 'SSH_AUTH_SOCK=/tmp/cpflow-test-agent.sock; export SSH_AUTH_SOCK;'
            echo 'SSH_AGENT_PID=123; export SSH_AGENT_PID;'
          fi
          exit 0
        SH
        fake_bin.join("ssh-agent").chmod(0o755)
        fake_bin.join("ssh-add").write("#!/bin/sh\ncat >/dev/null\n")
        fake_bin.join("ssh-add").chmod(0o755)
        github_output = Pathname(home).join("github-output")
        prepare_env = {
          "HOME" => home,
          "GITHUB_OUTPUT" => github_output.to_s,
          "PATH" => "#{fake_bin}:#{ENV.fetch('PATH')}",
          "DOCKER_BUILD_SSH_KEY" => "test-private-key",
          "DOCKER_BUILD_SSH_KNOWN_HOSTS" => "replacement-host-key"
        }

        expect(Open3.capture3(prepare_env, "bash", "-c", prepare_script).last).to be_success
        step_outputs = github_output.readlines(chomp: true).to_h { |line| line.split("=", 2) }
        persisted_env = {
          "CPFLOW_BUILD_SSH_PREPPED" => step_outputs.fetch("prepared"),
          "CPFLOW_KNOWN_HOSTS_HAD_ORIGINAL" => step_outputs.fetch("known_hosts_had_original"),
          "SSH_AUTH_SOCK" => step_outputs.fetch("ssh_auth_sock"),
          "SSH_AGENT_PID" => step_outputs.fetch("ssh_agent_pid")
        }
        cleanup_env = { "HOME" => home, "PATH" => "#{fake_bin}:#{ENV.fetch('PATH')}", **persisted_env }
        expect(Open3.capture3(cleanup_env, "bash", "-c", cleanup_script).last).to be_success

        expect(known_hosts.read).to eq("original-host-key\n")
        expect(ssh_dir.join("cpflow_known_hosts_backup")).not_to exist
        expect(ssh_dir.join("cpflow_build_key")).not_to exist

        known_hosts.write("later-user-managed-key\n")
        expect(Open3.capture3({ "HOME" => home }, "bash", "-c", cleanup_script).last).to be_success
        expect(known_hosts.read).to eq("later-user-managed-key\n")
      end
    end

    it "does not claim or restore a stale SSH backup rejected during preparation" do
      action = YAML.safe_load(build_action_path.read)
      steps = action.fetch("runs").fetch("steps")
      prepare_script = steps.find { |step| step["name"] == "Prepare SSH agent for Docker build" }.fetch("run")
      cleanup_script = steps.find { |step| step["name"] == "Clean up SSH build state" }.fetch("run")

      Dir.mktmpdir("cpflow-ssh-stale-backup") do |home|
        ssh_dir = Pathname(home).join(".ssh")
        ssh_dir.mkpath
        known_hosts = ssh_dir.join("known_hosts")
        backup = ssh_dir.join("cpflow_known_hosts_backup")
        known_hosts.write("current-host-key\n")
        backup.write("stale-host-key\n")
        env = {
          "HOME" => home,
          "GITHUB_OUTPUT" => Pathname(home).join("github-output").to_s,
          "DOCKER_BUILD_SSH_KEY" => "test-private-key",
          "DOCKER_BUILD_SSH_KNOWN_HOSTS" => "replacement-host-key"
        }

        expect(Open3.capture3(env, "bash", "-c", prepare_script).last).not_to be_success
        expect(Open3.capture3({ "HOME" => home }, "bash", "-c", cleanup_script).last).to be_success

        expect(known_hosts.read).to eq("current-host-key\n")
        expect(backup.read).to eq("stale-host-key\n")
      end
    end

    it "wires Docker build inputs through the review-app workflow" do
      contents = reusable_review_app_workflow_path.read
      expect(contents).to include(
        "docker_build_extra_args: |",
        "${{ vars.DOCKER_BUILD_EXTRA_ARGS }}",
        "${{ inputs.docker_build_extra_args }}"
      )
      expect(contents).to include("docker_build_ssh_key: ${{ secrets.DOCKER_BUILD_SSH_KEY }}")
      expect(contents).to include(
        "docker_build_ssh_known_hosts: ${{ vars.DOCKER_BUILD_SSH_KNOWN_HOSTS }}"
      )
    end

    it "builds the PR image before refreshing templates and deploying" do
      workflow = YAML.load_file(reusable_review_app_workflow_path, aliases: true)
      steps = workflow.dig("jobs", "deploy", "steps")
      refresh_step = steps.find { |step| step["name"] == "Refresh existing review app templates" }
      refresh_command = 'cpflow setup-app -a "${APP_NAME}" --org "${CPLN_ORG}" --refresh-templates ' \
                        '--bootstrap-image "${BUILT_IMAGE}"'

      expect(refresh_step).to include(
        "if" => "steps.config.outputs.ready == 'true' && steps.source.outputs.allowed == 'true' && " \
                "steps.check-app.outputs.exists == 'true'",
        "working-directory" => "app",
        "run" => include("set -euo pipefail", refresh_command)
      )
      expect(refresh_step).not_to have_key("continue-on-error")
      expect(steps.index(refresh_step)).to be > steps.index { |step| step["name"] == "Build Docker image" }
      expect(steps.index(refresh_step)).to be < steps.index { |step| step["name"] == "Deploy to Control Plane" }
    end

    it "gates review-app comment commands by repository permission and skips fork PRs" do
      reusable_workflow_paths = [reusable_review_app_workflow_path, reusable_delete_review_workflow_path]
      generated_wrappers = [review_app_workflow_path, delete_review_workflow_path].map(&:read)

      reusable_workflow_paths.each do |path|
        workflow = YAML.safe_load_file(path, aliases: true)
        authorization_job = workflow.fetch("jobs").fetch("authorize-comment-command")
        permission_step = authorization_job.fetch("steps").find { |step| step["id"] == "permission" }
        non_comment_step = authorization_job.fetch("steps").find { |step| step["id"] == "non-comment" }
        prepare_intent_step = authorization_job.fetch("steps").find do |step|
          step["name"] == "Prepare accepted review app intent"
        end
        record_intent_step = authorization_job.fetch("steps").find do |step|
          step["name"] == "Record accepted review app intent"
        end
        script = permission_step.fetch("run")

        expect(workflow.fetch("permissions")).to include("actions" => "write", "issues" => "write")
        expect(authorization_job.fetch("permissions")).to eq(
          "actions" => "read",
          "pull-requests" => "write"
        )
        expect(authorization_job.fetch("outputs")).to eq(
          "allowed" => "${{ steps.record.outputs.accepted || steps.intent.outputs.reuse }}"
        )
        expect(permission_step).not_to have_key("uses")
        expect(permission_step).to include(
          "shell" => "bash",
          "env" => {
            "GH_TOKEN" => "${{ github.token }}",
            "GH_REPO" => "${{ github.repository }}",
            "COMMENT_AUTHOR" => "${{ github.event.comment.user.login }}"
          }
        )
        expect(script).to include("set -euo pipefail")
        expect(script).to include('printf \'%s\\n\' \'allowed=false\' >> "$GITHUB_OUTPUT"')
        expect(script).to include(
          'gh api --method GET "repos/${GH_REPO}/collaborators/${COMMENT_AUTHOR}/permission" --jq \'.permission\''
        )
        expect(script).to include("write|maintain|admin)")
        expect(script).to include("read|triage|none)")
        expect(script).to include('printf \'%s\\n\' \'allowed=true\' >> "$GITHUB_OUTPUT"')
        expect(script).to include('if [[ -z "${permission}" ]]')
        expect(script).to include("Unexpected repository permission")
        expect(script).not_to include("${{")
        expect(non_comment_step).to include(
          "if" => "github.event_name != 'issue_comment'",
          "run" => include("allowed=true")
        )
        expect(prepare_intent_step).to include(
          "id" => "intent",
          "if" => include("github.event.issue.pull_request", "workflow_dispatch"),
          "env" => include(
            "GH_TOKEN" => "${{ github.token }}",
            "RUN_ID" => "${{ github.run_id }}",
            "RECONCILE_INTENT_RUN_ID" => "${{ github.event.inputs.reconcile_intent_run_id }}"
          ),
          "run" => include(
            "repos/${GH_REPO}/actions/runs/${RUN_ID}",
            "cpflow-review-app-intent-v1"
          )
        )
        expect(record_intent_step).to include(
          "id" => "record",
          "if" => "steps.intent.outputs.record == 'true'",
          "run" => include("repos/${GH_REPO}/issues/${PR_NUMBER}/comments", "accepted=true")
        )
      end
      expect(generated_wrappers).to all(
        include("github.event.comment.author_association")
          .and(include("author_association is a cheap caller-side cost filter"))
      )
      generated_wrappers.each do |contents|
        wrapper = YAML.safe_load(contents, aliases: true)
        triggers = wrapper["on"] || wrapper.fetch(true)
        expect(wrapper.fetch("permissions")).to include(
          "actions" => "write",
          "pull-requests" => "write"
        )
        expect(triggers.dig("workflow_dispatch", "inputs", "reconcile_intent_run_id")).to include(
          "required" => false,
          "type" => "string"
        )
      end
      contents = reusable_review_app_workflow_path.read
      expect(contents).to include("Review app deploys are skipped for fork pull requests.")
      expect(contents).to include("Review app deploys from fork pull requests require a branch")
      expect(contents).to include('echo "allowed=false" >> "$GITHUB_OUTPUT"')
    end

    it "keeps generated actions and runtime source separate from the app checkout" do
      contents = reusable_review_app_workflow_path.read

      expect(contents).to include("repository: ${{ job.workflow_repository }}")
      expect(contents).to include("ref: ${{ job.workflow_sha }}")
      expect(contents).to include("path: .cpflow")
      expect(contents).to include("path: app")
      expect(contents).to include("persist-credentials: false")
      expect(contents).to include("rm -rf app/.git")
      expect(contents).to include("working-directory: app")
      expect(contents).to include("working_directory: app")
    end

    it "passes GitHub event metadata through shell env vars instead of inline expressions" do
      contents = reusable_review_app_workflow_path.read

      expect(contents).to include("EVENT_NAME: ${{ github.event_name }}")
      expect(contents).to include("GH_REPO: ${{ github.repository }}")
      expect(contents).not_to include('case "${{ github.event_name }}"')
      expect(contents).not_to include('[[ "${{ github.event_name }}"')
    end

    it "distinguishes review-app not-found from cpflow exists errors" do
      contents = reusable_review_app_workflow_path.read

      expect(contents).to include("exists_status")
      expect(contents).to include("            3)")
      expect(contents).to include('echo "exists=false" >> "$GITHUB_OUTPUT"')
      expect(contents).to include("cpflow exists returned unexpected exit code")
    end

    it "documents that review app deployments bypass required branch-protection contexts" do
      expect(reusable_review_app_workflow_path.read).to include(
        "required_contexts: [], // intentional: review apps deploy regardless of required status checks"
      )
    end

    it "handles missing PR comment ids gracefully in the review-app workflow" do
      expect(reusable_review_app_workflow_path.read).to include(
        "Skipping PR comment update because no comment id was created."
      )
    end

    it "configures delete-review-app concurrency and handles missing comment ids" do
      contents = reusable_delete_review_workflow_path.read
      wrapper = YAML.safe_load_file(delete_review_workflow_path, aliases: true)
      expect(contents).to include("concurrency:")
      expect(contents).to include("group: cpflow-review-app-")
      expect(contents).to include("id: delete-app")
      expect(contents).to include("id: deactivate-deployments")
      expect(contents).to include("steps.delete-app.outcome == 'success'")
      expect(contents).to include("continue-on-error: true")
      expect(contents).to include("listDeploymentStatuses")
      expect(contents).to include('latestStatus?.state === "inactive"')
      expect(contents).to include("Review App Deleted, GitHub Deployment Cleanup Failed")
      expect(contents).to include("Fail when GitHub deployment cleanup failed")
      expect(contents).to include('pull_request_friendly: "true"')
      expect(contents).to include("Checkout repository")
      expect(contents).to include("path: app")
      expect(contents).to include("working_directory: app")
      expect(delete_review_workflow_path.read).to include("pull_request_target:")
      expect(delete_review_workflow_path.read).to include("pull_request_target is intentional")
      expect(delete_review_workflow_path.read).to include("mirrors the upstream job guard")
      expect(delete_review_workflow_path.read).to include("CPLN_TOKEN_STAGING: ${{ secrets.CPLN_TOKEN_STAGING }}")
      expect(delete_review_workflow_path.read).not_to include("secrets: inherit")
      expect(wrapper.fetch("permissions")).to include("deployments" => "write")
      expect(contents).to include(
        "Skipping delete status comment update because no comment id was created."
      )
    end

    it "gates delete-review-app downstream steps on cpflow-validate-config readiness" do
      contents = reusable_delete_review_workflow_path.read

      expect(contents).to include("id: config")
      expect(contents).to match(/steps\.config\.outputs\.ready == 'true'/)
      expect(contents).to include("Finalizer still runs after delete or deployment-cleanup failures")
      expect(contents).to include("if: always() && steps.config.outputs.ready == 'true'")
    end

    it "routes github-script step outputs through env vars instead of inline expressions" do
      review_contents = reusable_review_app_workflow_path.read

      expect(review_contents).not_to include('Number("${{ steps.create-comment.outputs.comment-id }}")')
      expect(review_contents).not_to include('"${{ steps.init-deployment.outputs.deployment-id }}"')
      expect(review_contents).not_to include('"${{ steps.workload.outputs.workload_url }}"')
      expect(review_contents).not_to include('"${{ job.status }}"')
      expect(review_contents).to include("COMMENT_ID: ${{ steps.create-comment.outputs.comment-id }}")
      expect(review_contents).to include("DEPLOYMENT_ID: ${{ steps.init-deployment.outputs.deployment-id }}")
      expect(review_contents).to include("APP_URL: ${{ steps.workload.outputs.app_url }}")
      expect(review_contents).to include("JOB_STATUS: ${{ job.status }}")

      delete_contents = reusable_delete_review_workflow_path.read

      expect(delete_contents).not_to include('Number("${{ steps.create-comment.outputs.comment-id }}")')
      expect(delete_contents).not_to include('"${{ job.status }}"')
      expect(delete_contents).to include("COMMENT_ID: ${{ steps.create-comment.outputs.comment-id }}")
      expect(delete_contents).to include("DELETE_OUTCOME: ${{ steps.delete-app.outcome }}")
      expect(delete_contents).to include(
        "DEACTIVATION_OUTCOME: ${{ steps.deactivate-deployments.outcome }}"
      )
    end

    it "uses shell env vars for stale review cleanup inputs" do
      contents = reusable_cleanup_stale_review_apps_workflow_path.read
      wrapper = cleanup_stale_review_apps_workflow_path.read
      action_contents = shared_action_path("cpflow-resolve-review-config").read

      expect(wrapper).to include("Cleanup targets the current inferred review-app prefix")
      expect(contents).to include("Resolve review app config")
      expect(contents).to include("uses: ./.cpflow/.github/actions/cpflow-resolve-review-config")
      expect(contents).to include("configured_review_app_prefix: ${{ vars.REVIEW_APP_PREFIX }}")
      expect(contents).to include("configured_cpln_org_staging: ${{ vars.CPLN_ORG_STAGING }}")
      expect(action_contents).to include("def safe_load_yaml_file(path)")
      expect(action_contents).to include("YAML.method(:safe_load).parameters")
      expect(action_contents).to include("YAML.safe_load(contents, [], [], true)")
      expect(action_contents).to include("omitted when pr_number is empty")
      expect(action_contents).to include('config = safe_load_yaml_file(".controlplane/controlplane.yml")')
      expect(action_contents).to include("unless config.is_a?(Hash)")
      expect(action_contents).to include('apps = config["apps"]')
      expect(action_contents).to include("unless apps.is_a?(Hash)")
      expect(action_contents).to include("validate_github_env_value!")
      expect(action_contents).to include("PR_NUMBER must be a positive integer")
      expect(action_contents).to include("Could not resolve review app config")
      expect(action_contents).to include("must contain only letters, numbers, and hyphens")
      expect(action_contents).to include('File.open(ENV.fetch("GITHUB_ENV"), "a")')
      expect(action_contents).to include('File.open(ENV.fetch("GITHUB_OUTPUT"), "a")')
      expect(contents).to include("Checkout caller repository")
      expect(contents).to include("path: app")
      expect(contents).to include("working_directory: app")
      expect(contents).to include('cpflow cleanup-stale-apps -a "${REVIEW_APP_PREFIX}"')
      expect(contents).to include("working-directory: app\n        env:\n          REVIEW_APP_PREFIX:")
      expect(contents).not_to include('cpflow cleanup-stale-apps -a "${{ vars.REVIEW_APP_PREFIX }}"')
      expect(contents).not_to include("variable:REVIEW_APP_PREFIX")
      expect(contents).not_to include("variable:CPLN_ORG_STAGING")
      expect(contents).to include("persist-credentials: false")
      expect(contents).to include("working_directory: .cpflow")
    end

    it "wires the help workflow author_association gate" do
      contents = help_workflow_path.read
      expect(contents).to include("github.event.comment.author_association")
      expect(contents).to include("contents: read")
      expect(contents).not_to include("control_plane_flow_ref:")
      expect(contents).not_to include("secrets: inherit")
      expect(reusable_help_workflow_path.read).to include('fs.readFileSync(".github/cpflow-help.md"')
      expect(reusable_pr_open_help_workflow_path.read).not_to include("vars.REVIEW_APP_PREFIX != ''")
    end

    it "pins the +review-app-* workflow trigger strings" do
      expect(review_app_workflow_path.read).to include(command_body_match_expression("+review-app-deploy"))
      expect(delete_review_workflow_path.read).to include(command_body_match_expression("+review-app-delete"))
      expect(help_workflow_path.read).to include(command_body_match_expression("+review-app-help"))
    end

    it "reacts immediately to trusted review-app comment commands" do
      review_contents = reusable_review_app_workflow_path.read
      delete_contents = reusable_delete_review_workflow_path.read
      help_contents = reusable_help_workflow_path.read

      expect(review_contents).to include("React to deploy command")
      expect(review_contents).to include("continue-on-error: true")
      expect(review_contents).to include("comment_id: context.payload.comment.id")
      expect(review_contents).to include('content: "rocket"')

      expect(delete_contents).to include("React to delete command")
      expect(delete_contents).to include("continue-on-error: true")
      expect(delete_contents).to include("comment_id: context.payload.comment.id")
      expect(delete_contents).to include('content: "eyes"')

      expect(help_contents).to include("React to help command")
      expect(help_contents).to include("continue-on-error: true")
      expect(help_contents).to include("comment_id: context.payload.comment.id")
      expect(help_contents).to include('content: "eyes"')
    end

    it "uses rich review-app deployment comment formatting" do
      contents = reusable_review_app_workflow_path.read

      expect(contents).to include("## 🚀 Starting deployment process...")
      expect(contents).to include("🏗️ Building Docker image for PR #${process.env.PR_NUMBER}")
      expect(contents).to include("📝 [View Build Logs]")
      expect(contents).to include("🎮 [Control Plane Console]")
      expect(contents).to include("## 🚀 Deploying to Control Plane...")
      expect(contents).to include("**Waiting for deployment to be ready...**")
      expect(contents).to include("## 🎉 Deploy Complete!")
      expect(contents).to include("### [Open Review App]")
      expect(contents).to include(
        "_Deployment successful for PR #${process.env.PR_NUMBER}, commit ${process.env.PR_SHA}_"
      )
      expect(contents).to include("📋 [View Completed Action Build and Deploy Logs]")
    end

    it "waits for review-app workload health before finalizing deployment success" do
      contents = reusable_review_app_workflow_path.read

      expect(contents).to include("- name: Wait for deployment health")
      expect(contents).to include("id: health-check")
      expect(contents).to include("uses: ./.cpflow/.github/actions/cpflow-wait-for-health")
      expect(contents).to include("workload_name: ${{ env.PRIMARY_WORKLOAD || 'rails' }}")
      expect(contents).to include("app_name: ${{ steps.review-config.outputs.app_name }}")
      expect(contents).to include("org: ${{ steps.review-config.outputs.cpln_org }}")
      expect(contents).not_to include("REVIEW_APP_HEALTH_CHECK_ACCEPTED_STATUSES:")
      expect(contents).to include("max_retries: ${{ vars.REVIEW_APP_HEALTH_CHECK_RETRIES || '24' }}")
      expect(contents).to include(
        "interval_seconds: ${{ vars.REVIEW_APP_HEALTH_CHECK_INTERVAL || '15' }}"
      )
      expect(contents).to include(
        "accepted_statuses: ${{ vars.REVIEW_APP_HEALTH_CHECK_ACCEPTED_STATUSES || '200 301 302' }}"
      )
      expect(contents).to include("curl_max_time: ${{ vars.REVIEW_APP_HEALTH_CHECK_CURL_MAX_TIME || '10' }}")
    end

    it "prefers the deployed app_domain for review-app links when available" do
      contents = reusable_review_app_workflow_path.read

      expect(contents).to include("VERIFIED_WORKLOAD_ENDPOINT: ${{ steps.health-check.outputs.endpoint }}")
      expect(contents).to include('workload_url="$(cpln workload get "${workload_name}"')
      expect(contents).to include('app_url="${VERIFIED_WORKLOAD_ENDPOINT:-${workload_url}}"')
      expect(contents).not_to include('workload_url="${{ steps.health-check.outputs.endpoint }}"')
      expect(contents).to include('gvc_json="$(cpln gvc get "${APP_NAME}" --org "${CPLN_ORG}" -o json')
      expect(contents).to include("Could not read GVC app_domain; falling back to verified workload endpoint.")
      expect(contents).to include('select(.name == "app_domain")')
      expect(contents).to include('host_suffix = ".cpln.app"')
      expect(contents).to include('cpln_gvc_alias_token = "$" + "(CPLN_GVC_ALIAS)"')
      expect(contents).to include(".gsub(cpln_gvc_alias_token, cpln_gvc_alias)")
      expect(contents).to include('.gsub("{{APP_NAME}}", app_name)')
      expect(contents).to include('echo "app_url=${app_url}"')
      expect(contents).to include("APP_URL: ${{ steps.workload.outputs.app_url }}")
      expect(contents).not_to include("APP_URL: ${{ steps.workload.outputs.workload_url }}")
    end

    it "builds review-app app_domain URLs from workload endpoints" do
      expect(
        run_review_app_url_script(
          workload_name: "rails",
          workload_url: "https://rails-abc123.cpln.app",
          app_domain_template: "https://rails-$(CPLN_GVC_ALIAS).example.test",
          app_name: "hichee-review-1"
        )
      ).to eq("https://rails-abc123.example.test/")

      expect(
        run_review_app_url_script(
          workload_name: "rails",
          workload_url: "https://rails-abc123.org-prefix.cpln.app",
          app_domain_template: "https://preview.example.test/{{APP_NAME}}?alias=$(CPLN_GVC_ALIAS)",
          app_name: "hichee-review-1"
        )
      ).to eq("https://preview.example.test/hichee-review-1?alias=abc123")

      expect(
        run_review_app_url_script(
          workload_name: "rails",
          workload_url: "not a uri",
          app_domain_template: "https://rails-$(CPLN_GVC_ALIAS).example.test",
          app_name: "hichee-review-1"
        )
      ).to eq("")

      expect(
        run_review_app_url_script(
          workload_name: "rails",
          workload_url: "https://rails-.cpln.app",
          app_domain_template: "https://rails-$(CPLN_GVC_ALIAS).example.test",
          app_name: "hichee-review-1"
        )
      ).to eq("")

      expect(
        run_review_app_url_script(
          workload_name: "rails",
          workload_url: "https://custom.example.test",
          app_domain_template: "https://rails-$(CPLN_GVC_ALIAS).example.test",
          app_name: "hichee-review-1"
        )
      ).to eq("")

      expect(
        run_review_app_url_script(
          workload_name: "rails",
          workload_url: "https://rails-abc123.cpln.app",
          app_domain_template: "not a uri",
          app_name: "hichee-review-1"
        )
      ).to eq("")
    end

    it "uses the standard endpoint alias for a BYOK review app vanity URL" do
      workload_json = {
        "status" => { "endpoint" => "https://rails-abc123.cpln.app" }
      }
      gvc_json = {
        "spec" => {
          "env" => [
            {
              "name" => "app_domain",
              "value" => "https://review-$(CPLN_GVC_ALIAS).vanity.example"
            }
          ]
        }
      }
      byok_endpoint = "https://rails-abc123.hetzner-byok.controlplane.us/"

      stdout, stderr, status, outputs = run_review_app_url_step(
        workload_json: workload_json,
        gvc_json: gvc_json,
        verified_endpoint: byok_endpoint
      )

      expect(status).to be_success, "#{stdout}\n#{stderr}"
      expect(outputs).to include("workload_url=https://rails-abc123.cpln.app")
      expect(outputs).to include("app_url=https://review-abc123.vanity.example/")
      expect(outputs).not_to include("app_url=#{byok_endpoint}")
    end

    it "supports an animated deploy status icon with a repository override" do
      contents = reusable_review_app_workflow_path.read

      expect(contents).to include("DEPLOYING_ICON_URL: ${{ vars.REVIEW_APP_DEPLOYING_ICON_URL }}")
      expect(contents).to include("DEFAULT_DEPLOYING_ICON_URL")
      expect(contents).to include("Pinned to the commit that introduced this SVG for immutability.")
      expect(contents).to include("replace this SHA, and regenerate user workflows")
      expect(contents).to include(
        "https://raw.githubusercontent.com/shakacode/control-plane-flow/7632313232b751aaa0bc55a122bf0615ff490345/docs/assets/cpflow-deploying.svg"
      )
      expect(contents).to include('parsedUrl.protocol === "https:"')
      expect(contents).to include("new URL(configuredDeployingIconUrl)")
      expect(contents).to include('configuredDeployingIconUrl.toLowerCase() === "none"')
      expect(contents).to include('"⏳"')
      expect(contents).to include('<img src="${deployingIconUrl}" alt="Deploying" width="20" height="20" />')
    end

    it "ships the default animated deployment icon asset" do
      asset_path = Pathname.new(__dir__).join("../../docs/assets/cpflow-deploying.svg").expand_path

      expect(asset_path).to exist
      expect(asset_path.read).to include("<animateTransform")
    end

    it "pins the +review-app-* commands in the PR-open message" do
      pr_open_help = reusable_pr_open_help_workflow_path.read

      expect(pr_open_help).to include('"# Review app commands"')
      expect(pr_open_help).to include('"- `+review-app-deploy`"')
      expect(pr_open_help).to include('"- `+review-app-delete`"')
      expect(pr_open_help).to include('"- `+review-app-help`"')
      expect(pr_open_help).to include('"For setup details, comment `+review-app-help`."')
      expect(pr_open_help).not_to include("`CPLN_TOKEN_STAGING` secret")
      expect(pr_open_help).not_to include('"---"')

      wrapper = pr_open_help_workflow_path.read
      expect(wrapper).to include("This is intentionally unconditional")
      expect(wrapper).to include("vars.REVIEW_APP_PREFIX != '' || vars.CPLN_ORG_STAGING != ''")
      expect(wrapper).not_to include("control_plane_flow_ref:")
      expect(wrapper).not_to include("secrets: inherit")
    end

    it "pins the +review-app-* commands in the long-form help markdown" do
      help_md = playground.join(".github/cpflow-help.md").read
      normalized_help = help_md.gsub(/\s+/, " ")

      expect(help_md).to include("`+review-app-deploy`")
      expect(help_md).to include("`+review-app-delete`")
      expect(help_md).to include("`+review-app-help`")
      expect(help_md).to include("You asked for review app help.")
      expect(help_md).to include("These commands are generated by [cpflow]")
      expect(help_md).to include("<details>")
      expect(help_md.scan("<details>").length).to eq(2)
      expect(help_md.scan("</details>").length).to eq(2)
      expect(help_md).to include("<summary>GitHub Actions setup options</summary>")
      expect(help_md).to include("## GitHub Actions Secrets")
      expect(help_md).to include("## GitHub Actions Variables")
      expect(help_md).to include("Service-account token scoped to the staging Control Plane org on controlplane.com.")
      expect(help_md).to include("Control Plane org on controlplane.com for staging and review apps.")
      expect(help_md).to include("</details>\n\n## Staging And Production")
      expect(help_md).to include("<summary>Version locking and advanced options</summary>")
      expect(help_md).to include("A single trailing newline from GitHub's comment editor is accepted.")
      expect(help_md).to include("vars.REVIEW_APP_PREFIX != '' || vars.CPLN_ORG_STAGING != ''")
      expect(help_md).to include("Before the first staging deploy")
      expect(help_md).to include("cpflow setup-app -a")
      expect(help_md).to include("app secret policy")
      expect(help_md).to include("For public repositories, use a staging/review token")
      expect(help_md).to include("production Control Plane resources")
      expect(help_md).to include("Generated review-app deploys skip fork PR")
      expect(help_md).to include("heads because Docker builds use repository secrets")
      expect(help_md).to include("Review apps run pull request code")
      expect(help_md).to include("review-app secret dictionaries limited to disposable databases")
      expect(help_md).to include("Add it as a secret on the 'production' GitHub Environment")
      expect(help_md).to include("permission to manage repository environments and secrets")
      expect(help_md).to include("gh secret set CPLN_TOKEN_PRODUCTION --repo OWNER/REPO --env production")
      expect(help_md).to include("gh secret list --repo OWNER/REPO --env production")
      expect(help_md).to include("preserves every top-level workflow")
      expect(help_md).to include("update-github-actions --workflows FILE...")
      expect(help_md).to include("pin-cpflow-github-ref --version vX.Y.Z")
      expect(help_md).to include("For a reviewed release, resolve its tag to the exact commit SHA")
      expect(help_md).to include("Freshly generated wrappers start with a Control Plane Flow release tag")
      expect(help_md).to include("replace that tag with its immutable commit SHA")
      expect(help_md).to include("must match that tag")
      expect(normalized_help).to include("Keep it unset after replacing the wrapper ref with an immutable SHA")
      expect(normalized_help).to include("then remove or rename the old generated validator")
      expect(help_md).not_to include("pin the tag in their `uses:` ref")
      expect(help_md).not_to include("update the generated wrappers in")
      expect(help_md).not_to include("control_plane_flow_ref")
    end

    it "documents Capacity AI guidance in the generated help markdown" do
      help_md = playground.join(".github/cpflow-help.md").read
      normalized_help = help_md.gsub(/\s+/, " ")
      # Exact phrasing -- update alongside the cpflow-help.md template if this copy changes.
      expected_guidance =
        "keep the app workload `type: standard` with one warm replica, " \
        "set its autoscaling metric to `disabled`, " \
        "and enable `capacityAI: true` so Control Plane can right-size CPU and memory allocation at that fixed " \
        "replica count"

      expect(normalized_help).to include(expected_guidance)
      expect(help_md).to include("Shared Postgres")
      expect(help_md).to include("stateful workloads")
      expect(help_md).to include("supported stateless app/service workloads")
      expect(help_md).to include("delete/recreate migration")
      expect(help_md).not_to include("serverless web workload with `minScale: 0`")
    end

    it "documents Docker build vars in the help markdown" do
      help_md_path = playground.join(".github/cpflow-help.md")
      contents = help_md_path.read
      expect(contents).to include("DOCKER_BUILD_EXTRA_ARGS")
      expect(contents).to include("Read-only, revocable deploy key")
      expect(contents).to include("Do not use a personal SSH key")
      expect(contents).to include("DOCKER_BUILD_SSH_KNOWN_HOSTS")
    end

    # Issue #341: version-locking guidance must not suggest a stale concrete runtime
    # override, and SHA-pinned wrappers must leave CPFLOW_VERSION unset.
    it "limits CPFLOW_VERSION to release-tag wrapper refs" do
      help_md = playground.join(".github/cpflow-help.md").read
      normalized_help = help_md.gsub(/\s+/, " ")

      expect(normalized_help).to include("supported only while the wrapper itself uses an actual release-tag ref")
      expect(normalized_help).to include("Keep it unset after replacing the wrapper ref with an immutable SHA")
      expect(help_md).not_to match(/CPFLOW_VERSION=\d+\.\d+\.\d+/)
    end

    it "documents the review-app deploying icon override in the help markdown" do
      help_md = playground.join(".github/cpflow-help.md").read

      expect(help_md).to include("REVIEW_APP_DEPLOYING_ICON_URL")
      expect(help_md).to include("Set to `none` to use the text fallback icon.")
    end

    it "wires Docker build inputs through the staging workflow" do
      contents = reusable_staging_workflow_path.read
      expect(contents).to include(
        "docker_build_extra_args: |",
        "${{ vars.DOCKER_BUILD_EXTRA_ARGS }}",
        "${{ inputs.docker_build_extra_args }}"
      )
      expect(contents).to include("docker_build_ssh_key: ${{ secrets.DOCKER_BUILD_SSH_KEY }}")
      expect(contents).to include(
        "docker_build_ssh_known_hosts: ${{ vars.DOCKER_BUILD_SSH_KNOWN_HOSTS }}"
      )
      expect(contents.scan("working_directory: .cpflow").length).to eq(2)
    end

    it "does not persist checkout credentials in staging jobs" do
      expect(reusable_staging_workflow_path.read.scan("persist-credentials: false").length).to eq(5)
    end

    it "documents the branch-filter trade-off and sets staging concurrency/vars" do
      wrapper = staging_workflow_path.read
      reusable = reusable_staging_workflow_path.read

      expect(wrapper).to include("GitHub does not allow repository vars in branch filters")
      expect(wrapper).to include('branches: ["main", "master"]')
      expect(wrapper).to include('staging_app_branch_default: ""')
      expect(reusable).to include(
        "STAGING_APP_BRANCH: ${{ vars.STAGING_APP_BRANCH || inputs.staging_app_branch_default }}"
      )
      expect(reusable).to include("cpflow-deploy-staging-${{ github.ref_name }}")
      expect(reusable).to include("variable:STAGING_APP_NAME")
    end

    it "completes the preview before starting the protected production job" do
      [reusable_promote_workflow_path, promote_workflow_path].each do |path|
        jobs = YAML.load_file(path).fetch("jobs")
        preview = jobs.fetch("preview-promotion")
        promotion = jobs.fetch("promote-to-production")
        expect(preview).not_to have_key("environment")
        expect(preview.to_s).not_to include("secrets.CPLN_TOKEN_PRODUCTION", "vars.PRODUCTION_APP_NAME")
        expect(promotion.fetch("needs")).to eq("preview-promotion")
        expect(promotion).to have_key("environment")
        expect(preview.fetch("steps").last.fetch("uses")).to eq("./.cpflow/.github/actions/cpflow-preview-promotion")
        ids = promotion.fetch("steps").map { |step| step["id"] }
        expect(ids.index("verify-preview")).to be > ids.index("staging-image")
        expect(ids.index("verify-preview")).to be > ids.index("capture-current")
        expect(ids.index("verify-preview")).to be < ids.index("copy-image")
      end
    end

    it "configures the promote workflow's concurrency, release tagging, and rollback guard" do
      contents = reusable_promote_workflow_path.read
      wrapper = promote_workflow_path.read
      default_ref = "v#{Cpflow::VERSION}"
      production_workflow_ref = "shakacode/control-plane-flow/.github/workflows/" \
                                "cpflow-promote-staging-to-production.yml"

      expect(wrapper).to include("This normal caller-repo job declares the protected production Environment")
      expect(wrapper).to include("environment:\n      name: production\n")
      expect(wrapper).to include("HEALTH_CHECK_RETRIES: ${{ vars.HEALTH_CHECK_RETRIES || '24' }}")
      expect(wrapper).to include("COPY_IMAGE_RETRIES: ${{ vars.COPY_IMAGE_RETRIES || '3' }}")
      expect(wrapper).to include("COPY_IMAGE_RETRY_INTERVAL: ${{ vars.COPY_IMAGE_RETRY_INTERVAL || '20' }}")
      expect(wrapper).to include("ROLLBACK_READINESS_RETRIES: ${{ vars.ROLLBACK_READINESS_RETRIES || '24' }}")
      expect(wrapper).to include("repository: shakacode/control-plane-flow")
      expect(wrapper).to include("ref: #{default_ref}")
      expect(wrapper).to include("control_plane_flow_ref: #{production_workflow_ref}@#{default_ref}")
      expect(wrapper).to include("CPLN_TOKEN_STAGING: ${{ secrets.CPLN_TOKEN_STAGING }}")
      expect(wrapper).to include("CPLN_TOKEN_PRODUCTION: ${{ secrets.CPLN_TOKEN_PRODUCTION }}")
      expect(wrapper).not_to include("uses: #{production_workflow_ref}")
      expect(wrapper).not_to include("production_environment: production")
      expect(wrapper).not_to include("secrets: inherit")
      expect(contents).to include("group: cpflow-promote-staging-to-production")
      expect(contents).to include("contents: read")
      expect(contents).to include("production_environment:")
      expect(contents).to include("default: production")
      expect(contents).to include("name: ${{ inputs.production_environment }}")
      expect(contents).to include("Validate production token")
      expect(contents).to include("CPLN_TOKEN_PRODUCTION is not set")
      expect(contents).to include("Normalize Control Plane org names")
      expect(contents).to include("contains embedded line endings")
      expect(contents).to include("steps.cpln-orgs.outputs.production")
      expect(wrapper).to include("Normalize Control Plane org names")
      expect(wrapper).to include("contains embedded line endings")
      expect(wrapper).to include("steps.cpln-orgs.outputs.production")
      expect(contents).to include("wrapper intentionally passes only CPLN_TOKEN_STAGING")
      expect(contents).to include("create-github-release:")
      expect(contents).to include("contents: write")
      expect(contents).to include("working_directory: .cpflow")
      expect(contents).to include("GH_REPO: ${{ github.repository }}")
      expect(contents).to include("Production-only variables")
      expect(contents).to include("WORKLOAD_NAMES: ${{ steps.workloads.outputs.names }}")
      expect(contents).to include("list_workload_env_names()")
      expect(contents).to include("check_required_vars intentionally mutates env_check_failed")
      expect(contents).to include(
        "Production workload '${workload_name}' is missing environment variables that exist in staging"
      )
      expect(wrapper).to include("WORKLOAD_NAMES: ${{ steps.workloads.outputs.names }}")
      expect(wrapper).to include("list_workload_env_names()")
      expect(wrapper).to include("check_required_vars intentionally mutates env_check_failed")
      expect(wrapper).to include(
        "Production workload '${workload_name}' is missing environment variables that exist in staging"
      )
      expect(contents).to include("PRIMARY_WORKLOAD is not configured")
      expect(contents).to include(%(puts "primary=\#{primary}"))
      expect(contents).to include("PRIMARY_WORKLOAD: ${{ steps.workloads.outputs.primary }}")
      expect(contents).to include("map({name, image})")
      expect(contents).to include("Could not retrieve current containers")
      expect(contents).to include("Could not parse rollback state")
      expect(contents).to include("Could not parse captured containers")
      expect(contents).to include("Could not build rollback image list")
      expect(contents).to include(".status.readyLatest // false")
      expect(wrapper).to include(".status.readyLatest // false")
      expect(contents).to include("Container set changed")
      expect(contents).to include('jq -r \'.[] | "\\(.name)\\t\\(.image)"\'')
      expect(contents).to include("spec.containers.${container_name}.image")
      expect(contents).not_to include("spec.containers[${index}].image")
      expect(contents).not_to include("index($container.name)")
      expect(contents).to include(
        'release_tag="production-${release_date}-${timestamp}-${GITHUB_RUN_ID}"'
      )
      expect(contents).to include("id: deploy-production")
      expect(contents).to include('export CPFLOW_DEPLOYMENT_STARTED_FILE="${deployment_marker_dir}/started"')
      expect(contents).to include('echo "deployment_started=true" >> "${GITHUB_OUTPUT}"')
      expect(contents).to include("steps.deploy-production.outputs.deployment_started == 'true'")
      expect(contents).not_to include("steps.deploy-production.outcome == 'failure'")
      expect(contents).to include("steps.capture-current.outputs.rollback_state != ''")
      expect(contents).to include("steps.capture-current.outputs.rollback_state != '{}'")
    end

    it "does not persist checkout credentials in the production promotion job" do
      expect(reusable_promote_workflow_path.read.scan("persist-credentials: false").length).to eq(4)
    end

    it "copies the image currently deployed on staging instead of the newest pushed staging image" do
      contents = reusable_promote_workflow_path.read
      wrapper = promote_workflow_path.read

      expect(contents).to include("id: staging-image")
      expect(contents).to include('CPLN_TOKEN="${CPLN_TOKEN_STAGING}" cpln workload get')
      expect(contents).to include('selected_workload="${PRIMARY_WORKLOAD}"')
      expect(contents).not_to include('selected_workload="${PRIMARY_WORKLOAD:-}"')
      expect(contents).to include("staging_image=\"${staging_image_ref##*/image/}\"")
      expect(contents).to include("CURRENT_STAGING_IMAGE: ${{ steps.staging-image.outputs.image }}")
      expect(contents).to include(
        'staging_org="$(sanitize_control_plane_name "CPLN_ORG_STAGING" ' \
        '"${CPLN_ORG_STAGING}")"'
      )
      expect(contents).to include(
        'production_org="$(sanitize_control_plane_name "CPLN_ORG_PRODUCTION" ' \
        '"${CPLN_ORG_PRODUCTION}")"'
      )
      expect(contents).to include("use lowercase alphanumeric characters and hyphens only")
      expect(contents).to include("CPLN_ORG_STAGING: ${{ steps.cpln-orgs.outputs.staging }}")
      expect(contents).to include("CPLN_ORG_PRODUCTION: ${{ steps.cpln-orgs.outputs.production }}")
      expect(contents).to include("COPY_IMAGE_RETRIES must be a non-negative integer")
      expect(contents).to include("COPY_IMAGE_RETRY_INTERVAL must be a non-negative integer")
      expect(contents).to include("copy_image_attempts=$((copy_image_retries + 1))")
      expect(contents).to include("Staging image '${STAGING_IMAGE}' was not found")
      expect(contents).to include(
        "uses: docker/setup-buildx-action@f87e5991a6d7451dcb8d9637bfbc97413f497069"
      )
      expect(contents).to include("id: copy-image")
      expect(contents).to include('staging_image="${STAGING_IMAGE}"')
      expect(contents).to include("STAGING_IMAGE is not set or is empty")
      expect(contents).to include('staging_image_without_digest="${staging_image%%@*}"')
      expect(contents).to include(
        'CPLN_TOKEN="${CPLN_TOKEN_STAGING}" cpln image get "${staging_image_without_digest}"'
      )
      expect(contents).to include('if [[ "${staging_image_without_digest}" == *:* ]]; then')
      expect(contents).to include('staging_tag="${staging_image_without_digest##*:}"')
      expect(contents).to include('staging_commit=""')
      expect(contents).to include('if [[ "${staging_tag}" == *_* ]]; then')
      expect(contents).to include('staging_commit="${staging_tag##*_}"')
      expect(contents).to include("does not include the commit suffix required for a traceable production release")
      expect(contents).to include('[[ "${staging_commit}" =~ ^[0-9a-f]{40}$ ]]')
      expect(contents).to include('echo "staging_commit=${staging_commit}" >> "$GITHUB_OUTPUT"')
      expect(contents).to include("workflow-level concurrency group serializes this sequence")
      expect(contents).to include("top-level concurrency group: cpflow-promote-staging-to-production")
      expect(wrapper).to include("does not include the commit suffix required for a traceable production release")
      expect(wrapper).to include('[[ "${staging_commit}" =~ ^[0-9a-f]{40}$ ]]')
      expect(wrapper).to include("top-level concurrency group: cpflow-promote-staging-to-production")
      expect(contents).to include('--prop "name~${PRODUCTION_APP_NAME}:" --max 0')
      expect(contents).to include("Could not determine the next production image number")
      expect(contents).to include('production_image="${PRODUCTION_APP_NAME}:$((latest_number + 1))"')
      expect(contents).to include('production_image="${production_image}_${staging_commit}"')
      expect(contents).to include('docker_config_dir="$(mktemp -d)"')
      expect(contents).to include("cleanup_copy_credentials")
      expect(contents).to include('export DOCKER_CONFIG="${docker_config_dir}"')
      expect(contents).to include('staging_registry="${CPLN_ORG_STAGING}.registry.cpln.io"')
      expect(contents).to include('production_registry="${CPLN_ORG_PRODUCTION}.registry.cpln.io"')
      expect(contents).to include('source_image_ref="${staging_registry}/${staging_image}"')
      expect(contents).to include('production_image_ref="${production_registry}/${production_image}"')
      expect(contents).to include("CPLN_TOKEN_PRODUCTION: ${{ secrets.CPLN_TOKEN_PRODUCTION }}")
      expect(contents).to include('docker login "${staging_registry}"')
      expect(contents).to include('docker login "${production_registry}"')
      expect(contents).to include("Failed to authenticate to staging registry")
      expect(contents).to include("Failed to authenticate to production registry")
      expect(contents).to include('docker buildx imagetools inspect "${production_image_ref}"')
      expect(contents).to include('for attempt in $(seq 1 "${copy_image_attempts}"); do')
      expect(contents).to include('docker buildx imagetools inspect "${source_image_ref}"')
      expect(contents).to include(
        "docker buildx imagetools create --prefer-index=false --tag " \
        "\"${production_image_ref}\" \"${source_image_ref}\""
      )
      expect(contents).to include('echo "image=${production_image}" >> "$GITHUB_OUTPUT"')
      expect(wrapper).to include('--target "${STAGING_COMMIT}"')
      expect(contents).to include("Image copy attempt ${attempt}/${copy_image_attempts} failed")
      expect(contents).to include("no attempts remain")
      expect(contents).to include("workload_name: ${{ steps.workloads.outputs.primary }}")
      expect(contents).not_to include("workload_name: ${{ env.PRIMARY_WORKLOAD || 'rails' }}")
      expect(contents).not_to include("CPLN_UPSTREAM_TOKEN:")
      expect(contents).not_to include("Pass the upstream token")
      expect(contents).not_to include('cpln profile create "${upstream_profile}"')
      expect(contents).not_to include("--profile \"${upstream_profile}\"")
      expect(contents).not_to include("cpln image docker-login")
      expect(contents).not_to include('cpln image copy "${STAGING_IMAGE}"')
      expect(contents).not_to include('docker manifest inspect "${source_image_ref}"')
      expect(contents).not_to include('docker pull "${source_image_ref}"')
      expect(contents).not_to include('docker tag "${source_image_ref}" "${production_image_ref}"')
      expect(contents).not_to include('docker push "${production_image_ref}"')
      expect(contents).not_to include("cpflow copy-image-from-upstream")
      expect(contents).not_to include("--cleanup")
    end

    it "detects release phase support from controlplane.yml instead of cpflow config text" do
      contents = detect_release_action_path.read

      expect(contents).to include('YAML.safe_load(File.read(".controlplane/controlplane.yml"), aliases: true)')
      expect(contents).to include("app_name.start_with?(name)")
      expect(contents).not_to include("cpflow config")
      expect(contents).not_to include("grep -qE")
    end

    it "emits a friendly error before reading a missing controlplane.yml" do
      contents = detect_release_action_path.read

      expect(contents).to include('unless File.file?(".controlplane/controlplane.yml")')
      expect(contents).to match(%r{`\.controlplane/controlplane\.yml` is missing.*?exit 1}m)
    end

    it "makes pull_request_target config validation skip cleanly when setup is incomplete" do
      contents = shared_action_path("cpflow-validate-config").read

      expect(contents).to include('pull_request_target"')
      expect(contents).to include('echo "ready=false" >> "$GITHUB_OUTPUT"')
    end

    it "reports a missing primary workload before polling health" do
      contents = wait_for_health_action_path.read

      expect(contents).to include("Workload '${CPFLOW_WORKLOAD_NAME}' not found")
      expect(contents).to include("Set PRIMARY_WORKLOAD to the correct workload name.")
      expect(contents).to include("has no endpoint yet; waiting for one to be assigned")
      expect(contents).to include(".status.readyLatest // false")
      expect(contents).to include("readyLatest=${latest_ready}")
      expect(contents).to include(".items[]?")
      expect(contents).to include(".status.deploying // false")
    end

    it "explains blocked secret access without logging untrusted status text" do
      message = "Deployment paused: identity cannot reveal secret. password=private-value\n::warning::injected"
      stdout, stderr, status = run_wait_for_health_action(
        workload_json: { "status" => { "message" => message } }, deployments_json: {}
      )

      expect(status).not_to be_success
      expect(stdout).to include("Check the workload identity's secret access")
      expect(stdout + stderr).not_to match(/private-value|injected/)
    end

    it "uses a healthy location endpoint when the standard endpoint is disabled on BYOK" do
      workload_json = {
        "status" => {
          "ready" => true,
          "readyLatest" => true,
          "endpoint" => "https://rails-72vs5vhw7ybfe.cpln.app"
        },
        "health" => { "readiness" => "Ready" }
      }
      deployments_json = {
        "items" => [
          {
            "name" => "hetzner-byok",
            "status" => {
              "ready" => true,
              "endpoint" => "https://rails-72vs5vhw7ybfe.hetzner-byok.controlplane.us/"
            }
          }
        ]
      }

      stdout, stderr, status, outputs = run_wait_for_health_action(
        workload_json: workload_json,
        deployments_json: deployments_json
      )

      expect(status).to be_success, "#{stdout}\n#{stderr}"
      expect(outputs).to include("healthy=true")
      expect(outputs).to include(
        "endpoint=https://rails-72vs5vhw7ybfe.hetzner-byok.controlplane.us/"
      )
    end

    it "prefers a healthy standard workload endpoint" do
      workload_json = {
        "status" => {
          "ready" => true,
          "readyLatest" => true,
          "endpoint" => "https://rails-standard.example.test/"
        },
        "health" => { "readiness" => "Ready" }
      }
      deployments_json = {
        "items" => [
          {
            "name" => "hetzner-byok",
            "status" => {
              "ready" => true,
              "endpoint" => "https://rails-location.example.test/"
            }
          }
        ]
      }

      stdout, stderr, status, outputs = run_wait_for_health_action(
        workload_json: workload_json,
        deployments_json: deployments_json
      )

      expect(status).to be_success, "#{stdout}\n#{stderr}"
      expect(outputs).to include("endpoint=https://rails-standard.example.test/"), "#{stdout}\n#{stderr}\n#{outputs}"
      expect(outputs).not_to include("endpoint=https://rails-location.example.test/")
    end

    it "waits when any deployment location is unsettled" do
      workload_json = {
        "status" => {
          "ready" => true,
          "readyLatest" => true,
          "endpoint" => "https://rails-abc123.cpln.app"
        }
      }
      deployments_json = {
        "items" => [
          {
            "name" => "ready-location",
            "status" => {
              "ready" => true,
              "deploying" => false,
              "endpoint" => "https://rails-abc123.ready.controlplane.us/"
            }
          },
          {
            "name" => "deploying-location",
            "status" => {
              "ready" => true,
              "deploying" => true,
              "endpoint" => "https://rails-abc123.deploying.controlplane.us/"
            }
          }
        ]
      }

      stdout, stderr, status, outputs = run_wait_for_health_action(
        workload_json: workload_json,
        deployments_json: deployments_json
      )

      expect(status).not_to be_success
      expect(stderr).to eq("")
      expect(stdout).to include("Deployment locations are not all ready (1 unsettled)")
      expect(stdout).not_to include("Location endpoint:")
      expect(outputs).to include("healthy=false")
    end

    it "uses a ready location endpoint when the standard endpoint is empty" do
      workload_json = {
        "status" => {
          "ready" => true,
          "readyLatest" => true,
          "endpoint" => ""
        }
      }
      location_endpoint = "https://rails-abc123.hetzner-byok.controlplane.us/"
      deployments_json = {
        "items" => [
          {
            "name" => "hetzner-byok",
            "status" => {
              "ready" => true,
              "deploying" => false,
              "endpoint" => location_endpoint
            }
          }
        ]
      }

      stdout, stderr, status, outputs = run_wait_for_health_action(
        workload_json: workload_json,
        deployments_json: deployments_json
      )

      expect(status).to be_success, "#{stdout}\n#{stderr}"
      expect(outputs).to include("endpoint=#{location_endpoint}")
    end

    it "uses the second location endpoint when the first is unhealthy" do
      workload_json = {
        "status" => {
          "ready" => true,
          "readyLatest" => true,
          "endpoint" => "https://rails-abc123.cpln.app"
        }
      }
      first_endpoint = "https://rails-abc123.first.controlplane.us/"
      second_endpoint = "https://rails-abc123.second.controlplane.us/"
      deployments_json = {
        "items" => [
          {
            "name" => "first",
            "status" => { "ready" => true, "deploying" => false, "endpoint" => first_endpoint }
          },
          {
            "name" => "second",
            "status" => { "ready" => true, "deploying" => false, "endpoint" => second_endpoint }
          }
        ]
      }

      stdout, stderr, status, outputs = run_wait_for_health_action(
        workload_json: workload_json,
        deployments_json: deployments_json,
        curl_statuses: {
          first_endpoint => "503",
          second_endpoint => "200"
        }
      )

      expect(status).to be_success, "#{stdout}\n#{stderr}"
      expect(stdout).to include("Location endpoint: #{first_endpoint}, HTTP status: 503")
      expect(stdout).to include("Location endpoint: #{second_endpoint}, HTTP status: 200")
      expect(outputs).to include("endpoint=#{second_endpoint}")
    end

    it "reports a bounded non-secret diagnostic when deployment lookup fails" do
      workload_json = {
        "status" => {
          "ready" => true,
          "readyLatest" => true,
          "endpoint" => "https://rails-abc123.cpln.app"
        }
      }
      deployments_error = "401 Unauthorized token=super-secret-value"

      stdout, stderr, status, outputs = run_wait_for_health_action(
        workload_json: workload_json,
        deployments_json: {},
        deployments_error: deployments_error
      )

      expect(status).not_to be_success
      expect(stderr).to eq("")
      expect(stdout).to include("Could not list location endpoints")
      expect(stdout).to include("authorization failure")
      expect(stdout).not_to include("super-secret-value")
      expect(outputs).to include("healthy=false")
    end

    # Issue #525: cpln 3.11.0 prints API errors to stderr as a JSON array with a numeric status.
    def cpln_api_error(status, message, id: "5fa02c6d-eae8-4474-b7a0-f929462f0ffa")
      JSON.pretty_generate([{ "message" => message, "id" => id, "status" => status }])
    end

    def ready_workload_json
      {
        "status" => {
          "ready" => true,
          "readyLatest" => true,
          "endpoint" => "https://rails-standard.example.test/"
        }
      }
    end

    it "retries transient workload lookup failures instead of reporting the workload missing" do
      workload_errors = [
        # The request ID contains "404", which must not read as a missing workload.
        cpln_api_error(503, "Service Unavailable", id: "a4040000-0000-4000-8000-000000000404"),
        cpln_api_error(429, "Too Many Requests"),
        "Error: connect ETIMEDOUT 203.0.113.10:443",
        # Only cpln's exact error JSON with an integer status is classified; anything else is retried.
        cpln_api_error("404\n", "SECRET-MARKER\n::error::injected"),
        cpln_api_error(404.5, "Malformed"),
        "[{\"message\": \"Malformed\", \"status\": 503.#{'0' * 200}}]",
        "[WARN] cached response {\"status\": 404}\nError: connect ETIMEDOUT",
        "[WARN] cached response\n#{cpln_api_error(404, 'Not Found')}"
      ]

      stdout, stderr, status, outputs, workload_get_count = run_wait_for_health_action(
        workload_json: ready_workload_json,
        deployments_json: { "items" => [] },
        workload_errors: workload_errors,
        max_retries: 9
      )

      expect(status).to be_success, "#{stdout}\n#{stderr}"
      expect(workload_get_count).to eq(9)
      expect(stdout.scan("Could not read workload 'rails'").size).to eq(8)
      expect(stdout).to include("(HTTP 503)", "(HTTP 429)")
      # The long 503.000... literal is still logged as a bounded "HTTP 503".
      expect(stdout.scan("(HTTP 503)").size).to eq(2)
      expect(stdout.scan("(HTTP status unavailable)").size).to eq(5)
      expect(stdout).not_to include("0000000000")
      expect(stdout + stderr).not_to include("203.0.113.10", "SECRET-MARKER", "injected")
      expect(stderr).not_to include("PRIMARY_WORKLOAD")
      expect(outputs).to include("healthy=true")
    end

    it "fails without the missing-workload diagnosis when lookups keep failing transiently" do
      stdout, stderr, status, outputs, workload_get_count = run_wait_for_health_action(
        workload_json: ready_workload_json,
        deployments_json: { "items" => [] },
        workload_errors: Array.new(2) { cpln_api_error(500, "Internal Server Error") },
        max_retries: 2
      )

      expect(status).not_to be_success
      expect(workload_get_count).to eq(2)
      expect(stdout.scan("Could not read workload 'rails'").size).to eq(2)
      expect(stderr).to include("Could not read workload 'rails' from Control Plane in 2 attempts")
      expect(stderr).not_to include("not found in GVC")
      expect(outputs).to include("healthy=false")
    end

    it "reports a missing workload on the first 404 without retrying or logging the CLI response" do
      stdout, stderr, status, outputs, workload_get_count = run_wait_for_health_action(
        workload_json: ready_workload_json,
        deployments_json: { "items" => [] },
        workload_errors: [
          cpln_api_error(404, "/org/hichee-staging/gvc/hichee-review-9652/workload/rails SECRET-MARKER")
        ],
        max_retries: 3
      )

      expect(status).not_to be_success
      expect(workload_get_count).to eq(1)
      expect(stdout).not_to include("Could not read workload")
      expect(stderr).to include("Workload 'rails' not found in GVC 'hichee-review-9652'.")
      expect(stderr).to include("Set PRIMARY_WORKLOAD to the correct workload name.")
      expect(stdout + stderr).not_to include("SECRET-MARKER")
      expect(outputs).to include("healthy=false")
    end

    [401, 403].each do |code|
      it "fails on the first #{code} without retrying" do
        stdout, stderr, status, outputs, workload_get_count = run_wait_for_health_action(
          workload_json: ready_workload_json,
          deployments_json: { "items" => [] },
          workload_errors: [cpln_api_error(code, "/org/<system>/user/SECRET-MARKER is not granted [view]")],
          max_retries: 3
        )

        expect(status).not_to be_success
        expect(workload_get_count).to eq(1)
        expect(stderr).to include("Control Plane denied access to workload 'rails'")
        expect(stderr).to include("Check that CPLN_TOKEN can view it.")
        expect(stderr).not_to include("PRIMARY_WORKLOAD")
        expect(stdout + stderr).not_to include("SECRET-MARKER")
        expect(outputs).to include("healthy=false")
      end
    end

    it "writes the delete-app script with the not-found guard message" do
      contents = delete_app_script_path.read

      expect(contents).to include("⚠️ Application does not exist")
      expect(contents).to include("exists_status")
      expect(contents).to include("  3)")
      expect(contents).to include("failed to determine whether application exists")
    end

    it "produces valid YAML for every generated workflow and action file" do
      (generated_yaml_paths + shared_yaml_paths).each do |path|
        expect { YAML.load_file(path, aliases: true) }.not_to raise_error
      end
    end

    it "skips startup checks for the local-only GitHub Actions generator command" do
      expect(Cpflow::Cli).not_to have_received(:check_cpln_version)
      expect(Cpflow::Cli).not_to have_received(:check_cpflow_version)
    end

    # Snapshot guard: every generated file must equal its canonical source with the documented
    # substitutions applied. This catches drift when the generator silently mutates
    # output (e.g. a refactor introduces an unintended transform) and forces template
    # changes to be reviewed line-by-line in the diff rather than relying on individual
    # `expect(...).to include(...)` assertions to remember every load-bearing line.
    it "emits files identical to their templates with default substitutions applied" do
      generated_file_sources = described_class.generated_file_sources

      expect(generated_file_sources).not_to be_empty

      generated_file_sources.each do |relative_path, source_path|
        source = source_path.read
        # Re-derive __CPFLOW_MINOR_SERIES__ here rather than calling cpflow_minor_series,
        # so this snapshot guard stays independent of the code under test.
        expected = source
                   .gsub("__CPFLOW_GITHUB_ACTIONS_REF__", "v#{Cpflow::VERSION}")
                   .gsub("__CPFLOW_MINOR_SERIES__", "#{Cpflow::VERSION.split('.').first(2).join('.')}.x")
                   .gsub("__STAGING_BRANCH_FILTER__", %("main", "master"))
                   .gsub("__STAGING_BRANCH_DEFAULT__", "")
        actual = playground.join(relative_path).read

        expect(actual).to eq(expected), "Drift in generated #{relative_path}"
      end
    end

    it "generates exactly the canonical source file set (catches accidental additions/removals)" do
      template_root = Cpflow.root_path.join("lib/github_flow_templates")
      template_files = Dir.glob(template_root.join("**", "*").to_s, File::FNM_DOTMATCH)
                          .select { |path| File.file?(path) }
                          .map { |path| Pathname.new(path).relative_path_from(template_root).to_s }
      expected = template_files.sort

      generated = Dir.glob(playground.join("**", "*").to_s, File::FNM_DOTMATCH)
                     .select { |path| File.file?(path) }
                     .map { |path| Pathname.new(path).relative_path_from(playground).to_s }
                     .sort

      expect(generated).to eq(expected)
    end
  end

  context "when update-github-actions runs in a fresh repository" do
    it "aborts with a clear message instead of silently bootstrapping wrappers" do
      inside_dir(playground) do
        result = run_cpflow_command("update-github-actions")

        expect(result[:status]).to eq(ExitCode::ERROR_DEFAULT)
        expect(result[:stderr]).to include("No generated cpflow GitHub Actions files")
        expect(result[:stderr]).to include("cpflow generate-github-actions")
        expect(playground.join(".github")).not_to exist
      end
    end
  end

  context "when update-github-actions finds only a stale generated local action" do
    before do
      write_vendored_action("cpflow-setup-environment", "name: Stale generated action\n")
    end

    it "refreshes helpers without touching the copy or opting into deployment workflows" do
      inside_dir(playground) do
        result = run_cpflow_command("update-github-actions")

        expect(result[:status]).to eq(0)
      end

      expect(generated_action_path("cpflow-setup-environment").read).to eq("name: Stale generated action\n")
      expect(review_app_workflow_path).not_to exist
      expect(test_cpflow_flow_path).to be_executable
    end
  end

  context "when one of the generated files already exists" do
    before do
      FileUtils.mkdir_p(test_cpflow_flow_path.dirname)
      test_cpflow_flow_path.write("existing-content\n")
    end

    it "warns and leaves the project untouched" do
      inside_dir(playground) do
        expect do
          Cpflow::Cli.start([described_class::NAME])
        end.to output(/already exist/).to_stderr

        expect(test_cpflow_flow_path.read).to eq("existing-content\n")
        expect(staging_workflow_path).not_to exist
      end
    end
  end

  context "when CPFLOW_GITHUB_ACTIONS_REF is blank" do
    before do
      stub_env("CPFLOW_GITHUB_ACTIONS_REF", "  ")
      inside_dir(playground) do
        Cpflow::Cli.start([described_class::NAME])
      end
    end

    it "falls back to the release tag default" do
      default_ref = "v#{Cpflow::VERSION}"

      expect(review_app_workflow_path.read).to include(
        "shakacode/control-plane-flow/.github/workflows/cpflow-deploy-review-app.yml@#{default_ref}"
      )
      expect(review_app_workflow_path.read).not_to include("control_plane_flow_ref:")
    end
  end

  context "when CPFLOW_GITHUB_ACTIONS_REF contains whitespace" do
    it "aborts before generating invalid workflow refs" do
      stub_env("CPFLOW_GITHUB_ACTIONS_REF", "feature branch")

      inside_dir(playground) do
        result = run_cpflow_command(described_class::NAME)

        expect(result[:status]).to eq(ExitCode::ERROR_DEFAULT)
        expect(result[:stderr]).to include("Invalid CPFLOW_GITHUB_ACTIONS_REF")
        expect(playground.join(".github")).not_to exist
      end
    end
  end

  context "when the repository already has unrelated GitHub files" do
    before do
      playground.join(".github").mkpath
      playground.join(".github/existing.yml").write("version: __CPFLOW_VERSION__\n")
    end

    it "does not rewrite the pre-existing files" do
      inside_dir(playground) do
        Cpflow::Cli.start([described_class::NAME])

        expect(playground.join(".github/existing.yml").read).to eq("version: __CPFLOW_VERSION__\n")
      end
    end
  end

  context "when a custom staging branch is provided" do
    before do
      inside_dir(playground) do
        Cpflow::Cli.start([described_class::NAME, "--staging-branch", "release@2025"])
      end
    end

    it "bakes that branch into the staging trigger and default branch check" do
      contents = staging_workflow_path.read

      expect(contents).to include('branches: ["release@2025"]')
      expect(contents).to include('staging_app_branch_default: "release@2025"')
    end
  end

  context "when a custom staging branch has unsafe characters" do
    it "aborts before generating files" do
      inside_dir(playground) do
        result = run_cpflow_command(described_class::NAME, "--staging-branch", "develop bad")

        expect(result[:status]).to eq(ExitCode::ERROR_DEFAULT)
        expect(result[:stderr]).to include("Invalid --staging-branch value")
        expect(playground.join(".github")).not_to exist
      end
    end

    it "rejects invalid git branch syntax" do
      inside_dir(playground) do
        result = run_cpflow_command(described_class::NAME, "--staging-branch", "feature..bad")

        expect(result[:status]).to eq(ExitCode::ERROR_DEFAULT)
        expect(result[:stderr]).to include("valid git branch name")
        expect(playground.join(".github")).not_to exist
      end
    end

    it "rejects forbidden git ref sequences" do
      inside_dir(playground) do
        result = run_cpflow_command(described_class::NAME, "--staging-branch", "feature@{bad")

        expect(result[:status]).to eq(ExitCode::ERROR_DEFAULT)
        expect(result[:stderr]).to include("valid git branch name")
        expect(playground.join(".github")).not_to exist
      end
    end
  end
end
