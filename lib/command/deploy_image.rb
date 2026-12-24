# frozen_string_literal: true

require "resolv"

module Command
  class DeployImage < Base # rubocop:disable Metrics/ClassLength
    WORKLOAD_IMAGE_UPDATE_MAX_ATTEMPTS = 30
    # Preserve the general failure cap; only optimistic-concurrency conflicts get the longer convergence window.
    WORKLOAD_IMAGE_UPDATE_CONFLICT_MAX_ATTEMPTS = 120
    WORKLOAD_IMAGE_UPDATE_CONFLICT_PATTERN =
      /(?:\b409\b|(?:\A|\n)[ \t]*(?:error:[ \t]*)?conflict[ \t]*(?:\r?\n|\z))/i

    NAME = "deploy-image"
    OPTIONS = [
      app_option(required: true),
      image_option,
      workload_option(repeatable: true),
      run_release_phase_option,
      use_digest_image_ref_option
    ].freeze
    DESCRIPTION = "Deploys the latest or a named image to app workloads, and runs a release script (optional)"
    LONG_DESCRIPTION = <<~DESC
      - Deploys the latest image to app workloads
      - Use `--image`/`-i` with `APP_NAME:TAG` to deploy that image instead of the latest one; it must exist and belong to the app
      - Use `APP_NAME:TAG@sha256:DIGEST` to also require that exact image; the command stops before changing anything if the tag now has another digest
      - Use `--workload`/`-w` one or more times to deploy only selected app workloads
      - If `deploy_order` is configured and no `--workload` is provided, deploys ordered workload groups one at a time and waits for each group to be ready before continuing
      - Workloads listed in `app_workloads` but omitted from `deploy_order` deploy last as an implicit final group
      - Runs a release script before deploying if `release_script` is specified in the `.controlplane/controlplane.yml` file and `--run-release-phase` is provided
      - The release script is run in the context of `cpflow run` with the latest image, or with the image named by `--image`
      - If the release script exits with a non-zero code, the command will stop executing and also exit with a non-zero code
      - If `use_digest_image_ref` is `true` in the `.controlplane/controlplane.yml` file or `--use-digest-image-ref` option is provided, deployed image's reference will include its digest
      - Repairs missing `shared_secret_grants` policy bindings before running a release phase or updating workloads
    DESC
    EXAMPLES = <<~EX
      ```sh
      # Deploys the latest image to all app workloads.
      cpflow deploy-image -a $APP_NAME

      # Deploys a specific image, even if a newer one exists.
      cpflow deploy-image -a $APP_NAME --image $APP_NAME:123

      # Deploys a specific image only if its tag has not been overwritten.
      cpflow deploy-image -a $APP_NAME --image $APP_NAME:123@sha256:$DIGEST

      # Deploys only one app workload.
      cpflow deploy-image -a $APP_NAME -w node-renderer

      # Deploys only selected app workloads.
      cpflow deploy-image -a $APP_NAME -w node-renderer -w sidekiq
      ```
    EX

    def call
      release_script = release_script_to_run
      image = resolve_image_to_deploy
      shared_secret_policy_grant_pairs = resolve_shared_secret_policy_grants
      workload_data_by_name = app_workload_data(workload_names_to_deploy)

      bind_shared_secret_policy_grants(shared_secret_policy_grant_pairs)
      run_release_script(release_script, image) if release_script
      deploy_image(image, workload_data_by_name)
    end

    private

    def workload_names_to_deploy
      app_workloads = config[:app_workloads]
      requested_workloads = requested_workload_names
      return app_workloads if requested_workloads.empty?

      ensure_workloads_configured!(requested_workloads, app_workloads)
      requested_workloads
    end

    def ensure_workloads_configured!(requested_workloads, app_workloads)
      requested_workloads.each do |workload|
        next if app_workloads.include?(workload)

        raise "Workload '#{workload}' must be listed in app_workloads for app '#{config.app}'."
      end
    end

    def app_workload_data(workloads)
      workloads.to_h do |workload|
        [workload, cp.fetch_workload!(workload)]
      end
    end

    def deploy_image(image, workload_data_by_name)
      deployed_endpoints = {}

      if deploy_in_order?
        deploy_image_to_ordered_workloads(image, workload_data_by_name, deployed_endpoints)
      else
        deployed_endpoints.merge!(deploy_image_to_workloads(image, workload_data_by_name))
      end
    ensure
      print_deployed_endpoints(deployed_endpoints)
    end

    def deploy_in_order?
      requested_workload_names.empty? && config.deploy_order
    end

    def deployment_groups(workload_data_by_name)
      ordered_groups = config.deploy_order
      ordered_workloads = ordered_groups.flatten
      unordered_workloads = workload_data_by_name.keys - ordered_workloads

      [*ordered_groups, unordered_workloads].reject(&:empty?)
    end

    def deploy_image_to_ordered_workloads(image, workload_data_by_name, deployed_endpoints)
      deployment_groups(workload_data_by_name).each do |group|
        deployed_endpoints.merge!(deploy_image_to_workloads(image, workload_data_by_name.slice(*group)))
        wait_for_workloads_ready(group)
      end
    end

    def requested_workload_names
      @requested_workload_names ||= Array(config.options[:workload]).map(&:to_s).uniq
    end

    def app_image?(image)
      image.to_s.match?(
        %r{\A(?:/org/#{Regexp.escape(config.org)}/image/)?#{Regexp.escape(config.app)}[:@]}
      )
    end

    def deploy_image_to_workloads(image, workload_data_by_name) # rubocop:disable Metrics/MethodLength
      deployed_endpoints = {}

      workload_data_by_name.each do |workload, workload_data|
        workload_data.dig("spec", "containers").each do |container|
          next unless app_image?(container["image"])

          container_name = container["name"]
          step("Deploying image '#{image}' for workload '#{workload}'") do
            update_workload_image_ref(workload, container_name, image)

            deployed_endpoints[workload] = endpoint_for_workload(workload_data)
            # A missing public endpoint is valid; the image update still completed successfully.
            true
          end
          # Deploy the first matching app-image container per workload; CPLN workloads
          # are expected to have a single container that runs the app image.
          break
        end
      end

      deployed_endpoints
    end

    def update_workload_image_ref(workload, container, image)
      attempts = 0
      mark_deployment_started

      loop do
        attempts += 1
        result = cp.workload_set_image_ref(workload, container: container, image: image)
        return true if result.fetch(:success)

        output = result.fetch(:output).to_s
        raise workload_image_update_error(output) if attempts >= workload_image_update_limit(output)

        wait_before_workload_image_update_retry
      end
    end

    def mark_deployment_started
      marker_path = ENV.fetch("CPFLOW_DEPLOYMENT_STARTED_FILE", "")
      File.write(marker_path, "started\n") unless marker_path.empty?
    end

    def workload_image_update_limit(output)
      return WORKLOAD_IMAGE_UPDATE_CONFLICT_MAX_ATTEMPTS if output.match?(WORKLOAD_IMAGE_UPDATE_CONFLICT_PATTERN)

      WORKLOAD_IMAGE_UPDATE_MAX_ATTEMPTS
    end

    def workload_image_update_error(output)
      output.strip.empty? ? "Command exited with non-zero status." : output
    end

    def wait_before_workload_image_update_retry
      progress.print(".")
      Kernel.sleep(1)
    end

    def print_deployed_endpoints(deployed_endpoints)
      progress.puts("\nDeployed endpoints:")
      deployed_endpoints.each do |workload, endpoint|
        progress.puts("  - #{workload}: #{endpoint || '(no public endpoint)'}")
      end
    end

    def resolve_image_to_deploy
      image, pinned_digest = requested_image&.split("@") || cp.latest_image
      # Preserve the pre-existing fail-fast check so missing images are reported
      # before workloads are touched.
      image_details = fetch_image_details!(image)

      return image unless pinned_digest || config.use_digest_image_ref?

      digest = image_digest!(image, image_details)
      if pinned_digest && digest != pinned_digest
        raise "Image '#{image}' now has digest '#{digest}' instead of '#{pinned_digest}', so its tag was overwritten."
      end

      # Control Plane accepts the tagged digest form returned here; the image is always app:TAG here.
      "#{image}@#{digest}"
    end

    def requested_image
      image = config.options[:image]
      return if image.nil?
      return image if image.match?(/\A#{Regexp.escape(config.app)}:\w[\w.-]*(?:@sha256:[a-f0-9]{64})?\z/)

      raise "--image '#{image}' must name an image of app '#{config.app}' as '#{config.app}:TAG' or " \
            "'#{config.app}:TAG@sha256:DIGEST'."
    end

    def fetch_image_details!(image)
      image_details = cp.fetch_image_details(image)
      raise image_not_found_message(image) if image_details.nil?

      image_details
    end

    def image_digest!(image, image_details)
      digest = image_details["digest"]
      raise "Image '#{image}' does not have a digest available." if digest.nil? || digest.empty?
      # SHA-256 only; expand the regex if Control Plane ever returns sha512 or other digest algorithms.
      # OCI digests are always lowercase hex per the OCI image spec.
      raise "Unexpected digest format for image '#{image}'." unless digest.match?(/\Asha256:[a-f0-9]{64}\z/)

      digest
    end

    def image_not_found_message(image)
      "Image '#{image}' does not exist in the Docker repository on Control Plane " \
        "(see https://console.cpln.io/console/org/#{config.org}/repository/#{config.app}). " \
        "Use `cpflow build-image` first."
    end

    def endpoint_for_workload(workload_data)
      endpoint = workload_data.dig("status", "endpoint")
      return fallback_endpoint_for_workload(workload_data) unless endpoint

      Resolv.getaddress(endpoint.split("/").last)
      endpoint
    rescue Resolv::ResolvError
      fallback_endpoint_for_workload(workload_data)
    end

    def fallback_endpoint_for_workload(workload_data)
      deployments = cp.fetch_workload_deployments(workload_data["name"])
      deployments.dig("items", 0, "status", "endpoint")
    end

    def release_script_to_run
      return unless config.options[:run_release_phase]

      release_script = config[:release_script]
      return release_script if release_script.is_a?(String) && !release_script.strip.empty?

      raise "release_script must be configured when --run-release-phase is provided."
    end

    def run_release_script(release_script, image)
      run_command_in_image(release_script, image: requested_image ? image : "latest", title: "release script")
    end
  end
end
