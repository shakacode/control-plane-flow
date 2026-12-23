# frozen_string_literal: true

require "cgi"
require "shellwords"

class Controlplane # rubocop:disable Metrics/ClassLength
  attr_reader :config, :api, :gvc, :org

  NO_IMAGE_AVAILABLE = "NO_IMAGE_AVAILABLE"

  def initialize(config)
    @config = config
    @api = ControlplaneApi.new
    @gvc = config.app
    @org = config.org

    ensure_org_exists! if org
  end

  # profile

  def profile_switch(profile)
    ENV["CPLN_PROFILE"] = profile
    ControlplaneApiDirect.reset_api_token
  end

  def profile_exists?(profile)
    cmd = ["cpln", "profile", "get", profile, "-o", "yaml"]
    perform_yaml!(cmd).length.positive?
  end

  def profile_create(profile, token)
    sensitive_data_pattern = /(?<=--token ).+\z/m
    cmd = ["cpln", "profile", "create", profile, "--token", token]
    perform!(cmd, sensitive_data_pattern: sensitive_data_pattern)
  end

  def profile_delete(profile)
    cmd = ["cpln", "profile", "delete", profile]
    perform!(cmd)
  end

  # image

  def latest_image(a_gvc = gvc, a_org = org)
    @latest_image ||= {}
    @latest_image[a_gvc] ||=
      begin
        items = query_images(a_gvc, a_org)["items"]
        latest_image_from(items, app_name: a_gvc)
      end
  end

  def latest_image_next(a_gvc = gvc, a_org = org, commit: nil)
    commit ||= config.options[:commit]

    @latest_image_next ||= {}
    @latest_image_next[a_gvc] ||= begin
      latest_image_name = latest_image(a_gvc, a_org)
      image = latest_image_name.split(":").first
      image += ":#{extract_image_number(latest_image_name) + 1}"
      image += "_#{commit}" if commit
      image
    end
  end

  def latest_image_from(items, app_name: gvc, name_only: true)
    matching_items = items.select { |item| item["name"].start_with?("#{app_name}:") }

    # Or special string to indicate no image available
    if matching_items.empty?
      name_only ? "#{app_name}:#{NO_IMAGE_AVAILABLE}" : nil
    else
      latest_item = matching_items.max_by { |item| DateTime.parse(item["created"]) }
      name_only ? latest_item["name"] : latest_item
    end
  end

  def extract_image_number(image_name)
    return 0 if image_name.end_with?(NO_IMAGE_AVAILABLE)

    image_name.match(/:(\d+)/)&.captures&.first.to_i
  end

  def extract_image_commit(image_name)
    image_name.match(/_(\h+)$/)&.captures&.first
  end

  def query_images(a_gvc = gvc, a_org = org, partial_gvc_match: nil)
    partial_gvc_match = config.should_app_start_with?(a_gvc) if partial_gvc_match.nil?
    gvc_op = partial_gvc_match ? "~" : "="

    api.query_images(org: a_org, gvc: a_gvc, gvc_op_type: gvc_op)
  end

  def image_build(image, dockerfile:, docker_context:, docker_args: [], build_args: [])
    # https://docs.controlplane.com/guides/push-image#step-2
    # Might need to use `docker buildx build` if compatiblitity issues arise
    cmd = ["docker", "build", "--platform=linux/amd64", "-t", image, "-f", dockerfile]
    cmd << "--progress=plain" if ControlplaneApiDirect.trace

    cmd.concat(docker_args)
    build_args.each { |build_arg| cmd.push("--build-arg", build_arg) }
    cmd << docker_context

    perform!(cmd)
  end

  def fetch_image_details(image)
    api.fetch_image_details(org: org, image: image)
  end

  def image_delete(image)
    api.image_delete(org: org, image: image)
  end

  def image_login(org_name = config.org)
    cmd = ["cpln", "image", "docker-login", "--org", org_name]
    perform!(cmd, output_mode: :none)
  end

  def image_pull(image)
    cmd = ["docker", "pull", image]
    perform!(cmd, output_mode: :none)
  end

  def image_tag(old_tag, new_tag)
    cmd = ["docker", "tag", old_tag, new_tag]
    perform!(cmd)
  end

  def image_push(image)
    cmd = ["docker", "push", image]
    perform!(cmd)
  end

  # gvc

  def fetch_gvcs
    api.gvc_list(org: org)
  end

  def gvc_query(app_name = config.app)
    # When `match_if_app_name_starts_with` is `true`, we query for any gvc containing the name,
    # otherwise we query for a gvc with the exact name.
    op = config.should_app_start_with?(app_name) ? "~" : "="

    cmd = ["cpln", "gvc", "query", "--org", org, "-o", "yaml", "--prop", "name#{op}#{app_name}"]
    perform_yaml!(cmd)
  end

  def fetch_gvc(a_gvc = gvc, a_org = org)
    api.gvc_get(gvc: a_gvc, org: a_org)
  end

  def fetch_gvc!(a_gvc = gvc)
    gvc_data = fetch_gvc(a_gvc)
    return gvc_data if gvc_data

    raise "Can't find app '#{gvc}', please create it with 'cpflow setup-app -a #{config.app}'."
  end

  def gvc_delete(a_gvc = gvc)
    api.gvc_delete(gvc: a_gvc, org: org)
  end

  # workload

  def fetch_workloads(a_gvc = gvc)
    api.workload_list(gvc: a_gvc, org: org)
  end

  def fetch_workloads_by_org(a_org = org)
    api.workload_list_by_org(org: a_org)
  end

  def fetch_workload(workload, a_gvc = gvc)
    api.workload_get(workload: workload, gvc: a_gvc, org: org)
  end

  def fetch_workload_with_status(workload)
    result = workload_status_result(workload)

    unless result[:success]
      Shell.warn("Failed to fetch status for '#{workload}': #{result[:error_output].to_s.strip}")
      return
    end

    JSON.parse(result[:output])
  rescue JSON::ParserError => e
    Shell.warn("Failed to parse status for '#{workload}': #{e.message}")
    nil
  end

  def workload_status_result(workload)
    # The direct API response omits computed fields such as status.readyLatest.
    args = ["cpln", "workload", "get", workload, "--gvc", gvc, "--org", org, "-o", "json"]
    Shell.debug("CMD", Shellwords.join(args))
    Shell.cmd(*args, separate_stderr: true)
  end
  private :workload_status_result

  def fetch_workload!(workload, a_gvc = gvc)
    workload_data = fetch_workload(workload, a_gvc)
    return workload_data if workload_data

    raise "Can't find workload '#{workload}', " \
          "please create it with 'cpflow apply-template #{workload} -a #{a_gvc}'."
  end

  def query_workloads(workload, a_gvc = gvc, a_org = org, partial_workload_match: false, partial_gvc_match: nil)
    partial_gvc_match = config.should_app_start_with?(a_gvc) if partial_gvc_match.nil?
    gvc_op = partial_gvc_match ? "~" : "="
    workload_op = partial_workload_match ? "~" : "="

    api.query_workloads(org: a_org, gvc: a_gvc, workload: workload, gvc_op_type: gvc_op, workload_op_type: workload_op)
  end

  def fetch_workload_replicas(workload, location:)
    cmd = [
      "cpln", "workload", "replica", "get", workload,
      *gvc_org_args, "--location", location, "-o", "yaml"
    ]
    perform_yaml(cmd, err: File::NULL)
  end

  def stop_workload_replica(workload, replica, location:)
    cmd = [
      "cpln", "workload", "replica", "stop", workload,
      *gvc_org_args, "--replica-name", replica, "--location", location
    ]
    perform(cmd, output_mode: :none)
  end

  def fetch_workload_deployments(workload)
    api.workload_deployments(workload: workload, gvc: gvc, org: org)
  end

  def workload_deployment_version_ready?(version, next_version)
    return false unless version["workload"] == next_version

    version["containers"]&.all? do |_, container|
      container.dig("resources", "replicas") == container.dig("resources", "replicasReady")
    end
  end

  def workload_deployments_ready?(workload, location:, expected_status:) # rubocop:disable Metrics/CyclomaticComplexity
    deployed_replicas = fetch_workload_replicas(workload, location: location)&.dig("items")&.length || 0
    return deployed_replicas.zero? if expected_status == false

    deployments = fetch_workload_deployments(workload)["items"]
    deployments.all? do |deployment|
      next_version = deployment.dig("status", "expectedDeploymentVersion")

      deployment.dig("status", "versions")&.all? do |version|
        workload_deployment_version_ready?(version, next_version)
      end
    end
  end

  def workload_set_image_ref(workload, container:, image:)
    cmd = [
      "cpln", "workload", "update", workload,
      "--gvc", gvc, "--org", org,
      "--set", "spec.containers.#{container}.image=/org/#{config.org}/image/#{image}"
    ]
    Shell.debug("CMD", Shellwords.join(cmd))
    perform_with_output(cmd)
  end

  def set_workload_env_var(workload, container:, name:, value:)
    data = fetch_workload!(workload)
    data["spec"]["containers"].each do |container_data|
      next unless container_data["name"] == container

      container_data["env"].each do |env_data|
        next unless env_data["name"] == name

        env_data["value"] = value
      end
    end

    api.update_workload(org: org, gvc: gvc, workload: workload, data: data)
  end

  def set_workload_suspend(workload, value, a_gvc = gvc, missing_ok: false)
    data = missing_ok ? fetch_workload(workload, a_gvc) : fetch_workload!(workload, a_gvc)
    return true if missing_ok && data.nil?

    # Any version counts: this update could raise the workload to a version recorded ahead of it.
    age_record = /\A#{Regexp.escape(data['id'].to_s)}:[1-9]\d*\z/
    data["tags"]["cpflow/age-stop"] = "manual" if data.dig("tags", "cpflow/age-stop").to_s.match?(age_record)
    data["spec"]["defaultOptions"]["suspend"] = value

    result = api.update_workload(org: org, gvc: a_gvc, workload: workload, data: data)
    return true if missing_ok && result.nil?

    result
  end

  def workload_suspended?(workload)
    details = fetch_workload!(workload)
    details["spec"]["defaultOptions"]["suspend"]
  end

  def workload_force_redeployment(workload)
    cmd = ["cpln", "workload", "force-redeployment", workload, *gvc_org_args]
    perform!(cmd)
  end

  def delete_workload(workload, a_gvc = gvc)
    api.delete_workload(org: org, gvc: a_gvc, workload: workload)
  end

  def workload_connect(workload, location:, container: nil, shell: nil)
    cmd = ["cpln", "workload", "connect", workload, *gvc_org_args, "--location", location]
    cmd.push("--container", container) if container
    cmd.push("--shell", shell) if shell
    perform!(cmd, output_mode: :all)
  end

  def workload_exec(workload, replica, location:, container: nil, command: nil)
    cmd = [
      "cpln", "workload", "exec", workload,
      "--gvc", gvc, "--org", org,
      "--replica", replica, "--location", location, "-it"
    ]
    cmd.push("--container", container) if container
    cmd << "--"
    cmd.concat(Array(command))
    perform(cmd, output_mode: :all)
  end

  def start_cron_workload(workload, job_start_yaml, location:)
    Tempfile.create do |f|
      f.write(job_start_yaml)
      f.rewind

      cmd = [
        "cpln", "workload", "cron", "start", workload,
        *gvc_org_args, "--file", f.path, "--location", location, "-o", "yaml"
      ]
      perform_yaml(cmd)
    end
  end

  def fetch_workload_command(workload, job_id, timeout_seconds: nil)
    org_name, gvc_name, workload_name, command_id = [org, gvc, workload, job_id].map do |segment|
      CGI.escapeURIComponent(segment)
    end
    path = "/org/#{org_name}/gvc/#{gvc_name}/workload/#{workload_name}/-command/#{command_id}"
    perform_yaml(["cpln", "rest", "get", path, "-o", "yaml"], timeout_seconds: timeout_seconds)
  end

  def cron_workload_deployed_version(workload)
    current_deployment = fetch_workload_deployments(workload)&.dig("items")&.first
    return nil unless current_deployment

    ready = current_deployment.dig("status", "ready")
    last_processed_version = current_deployment.dig("status", "lastProcessedVersion")

    ready ? last_processed_version : nil
  end

  # volumeset

  def fetch_volumesets(a_gvc = gvc)
    api.list_volumesets(org: org, gvc: a_gvc)
  end

  def delete_volumeset(volumeset, a_gvc = gvc)
    api.delete_volumeset(org: org, gvc: a_gvc, volumeset: volumeset)
  end

  # domain

  def find_domain_route(data)
    port = data["spec"]["ports"].find { |current_port| [80, 443].include?(current_port["number"]) }
    return nil if port.nil? || port["routes"].nil?

    route = port["routes"].find { |current_route| current_route["prefix"] == "/" }
    return nil if route.nil?

    route
  end

  def find_domain_for(workloads)
    domains = api.list_domains(org: org)["items"]
    domains.find do |domain_data|
      route = find_domain_route(domain_data)
      next false if route.nil?

      workloads.any? { |workload| route["workloadLink"].match?(%r{/org/#{org}/gvc/#{gvc}/workload/#{workload}}) }
    end
  end

  def fetch_domain(domain)
    domain_data = api.fetch_domain(org: org, domain: domain)
    route = find_domain_route(domain_data)
    return nil if route.nil?

    domain_data
  end

  def domain_workload_matches?(data, workload)
    route = find_domain_route(data)
    route["workloadLink"].match?(%r{/org/#{org}/gvc/#{gvc}/workload/#{workload}})
  end

  def set_domain_workload(data, workload)
    route = find_domain_route(data)
    route["workloadLink"] = "/org/#{org}/gvc/#{gvc}/workload/#{workload}"

    api.update_domain(org: org, domain: data["name"], data: data)
  end

  # logs

  def logs(workload:, limit:, since:, replica: nil)
    query_parts = ["gvc=\"#{gvc}\"", "workload=\"#{workload}\""]
    query_parts.push("replica=\"#{replica}\"") if replica
    query = "{#{query_parts.join(',')}}"

    cmd = [
      "cpln", "logs", query, "--org", org, "-t", "-o", "raw",
      "--limit", limit.to_s, "--since", since.to_s
    ]
    perform!(cmd, output_mode: :all)
  end

  def log_get(workload:, from:, to:, replica: nil)
    api.log_get(org: org, gvc: gvc, workload: workload, replica: replica, from: from, to: to)
  end

  # secrets

  def fetch_secret(secret)
    api.fetch_secret(org: org, secret: secret)
  end

  def reveal_secret(secret, required: false)
    api.reveal_secret(org: org, secret: secret, required: required)
  end

  def create_sensitive_secret(secret, data)
    api.create_sensitive_secret(org: org, secret: secret, app: gvc, data: data)
  end

  def patch_sensitive_secret_data(secret, data)
    api.patch_sensitive_secret_data(org: org, secret: secret, data: data)
  end

  def secret_access_report(secret)
    api.secret_access_report(org: org, secret: secret)
  end

  def delete_secret(secret)
    api.delete_secret(org: org, secret: secret)
  end

  # identities

  def fetch_identity(identity, a_gvc = gvc)
    api.fetch_identity(org: org, gvc: a_gvc, identity: identity)
  end

  # policies

  def fetch_policy(policy)
    api.fetch_policy(org: org, policy: policy)
  end

  def delete_policy(policy)
    api.delete_policy(org: org, policy: policy)
  end

  def bind_identity_to_policy(identity_link, policy)
    cmd = [
      "cpln", "policy", "add-binding", policy,
      "--org", org,
      "--identity", identity_link,
      "--permission", "reveal"
    ]
    perform!(cmd)
  end

  def unbind_identity_from_policy(identity_link, policy, permission: "reveal")
    cmd = [
      "cpln", "policy", "remove-binding", policy,
      "--org", org,
      "--identity", identity_link,
      "--permission", permission
    ]
    perform!(cmd)
  end

  # apply
  def apply_template(data, wait: false) # rubocop:disable Metrics/MethodLength
    Tempfile.create do |f|
      f.write(data)
      f.rewind
      cmd = ["cpln", "apply", *gvc_org_args, "--file", f.path]
      cmd << "--ready" if wait && ENV.fetch("DISABLE_APPLY_READY", nil).nil?
      spawn_options = {}
      spawn_options[:err] = Shell.tmp_stderr if Shell.should_hide_output?

      Shell.debug("CMD", Shellwords.join(cmd))

      result = Shell.cmd(*cmd, **spawn_options)
      return parse_apply_result(result[:output]) if result[:success]

      Shell.abort("Command exited with non-zero status.") unless Shell.tmp_stderr
    end
  end

  def apply_hash(data, wait: false)
    apply_template(data.to_yaml, wait: wait)
  end

  def parse_apply_result(result) # rubocop:disable Metrics/CyclomaticComplexity, Metrics/MethodLength, Metrics/PerceivedComplexity
    items = []

    lines = result.split("\n")
    lines.each do |line|
      # The line can be in one of these formats:
      # - "Created /org/shakacode-open-source-examples/gvc/my-app-staging"
      # - "Created /org/shakacode-open-source-examples/gvc/my-app-staging/workload/redis"
      # - "Updated gvc 'tutorial-app-test-1'"
      # - "Updated workload 'redis'"
      if line.start_with?("Created")
        matches = line.match(%r{Created\s/org/[^/]+/gvc/([^/]+)($|(/([^/]+)/([^/]+)$))})&.captures
        next unless matches

        app, _, __, kind, name = matches
        if kind
          items.push({ kind: kind, name: name })
        else
          items.push({ kind: "app", name: app })
        end
      else
        matches = line.match(/Updated\s([^\s]+)\s'([^\s]+)'$/)&.captures
        next unless matches

        kind, name = matches
        kind = "app" if kind == "gvc"
        items.push({ kind: kind, name: name })
      end
    end

    items
  end

  private

  def org_exists?
    result = api.list_orgs

    # HTTP 404 from the list-orgs endpoint returns nil in ControlplaneApiDirect.
    # Defer scoped-token/org problems to the command's target API call, which
    # can produce a resource-specific error.
    return true unless result

    items = result.fetch("items", [])
    items.any? { |item| item["name"] == org }
  rescue ControlplaneApiDirect::ForbiddenError => e
    raise unless e.url == ControlplaneApi::LIST_ORGS_PATH

    true
  end

  def ensure_org_exists!
    return if org_exists?

    raise "Can't find org '#{org}', please create it in the Control Plane dashboard " \
          "or ensure that the name is correct."
  end

  # `output_mode` can be :all, :errors_only or :none. Redirection is expressed as
  # Process.spawn options so argv commands never need to pass through a shell.
  def command_spawn_options(output_mode = nil)
    output_mode ||= determine_command_output_mode
    return {} if output_mode == :all
    return { out: File::NULL } if output_mode == :errors_only
    return { out: File::NULL, err: File::NULL } if output_mode == :none

    raise "Invalid command output mode '#{output_mode}'."
  end

  def determine_command_output_mode
    if ENV.fetch("HIDE_COMMAND_OUTPUT", nil) == "true"
      :none
    elsif Shell.should_hide_output?
      :errors_only
    else
      :all
    end
  end

  def perform(cmd, output_mode: nil, sensitive_data_pattern: nil)
    validate_argv!(cmd)
    spawn_options = command_spawn_options(output_mode)

    debug_cmd = Shellwords.join(cmd)
    Shell.debug("CMD", debug_cmd, sensitive_data_pattern: sensitive_data_pattern)

    kernel_system_with_pid_handling(cmd, **spawn_options)
  end

  # NOTE: full analogue of Kernel.system which returns pids and saves it to child_pids for proper killing.
  # Returns true on zero exit, false on non-zero exit, nil when the process was signal-killed.
  # SystemCallError (e.g. cpln binary missing) propagates — startup checks ensure this is unreachable in practice.
  def kernel_system_with_pid_handling(cmd, **spawn_options)
    validate_argv!(cmd)

    pid = Process.spawn(*cmd, **spawn_options)
    $child_pids << pid # rubocop:disable Style/GlobalVars

    _, status = Process.wait2(pid)
    $child_pids.delete(pid) # rubocop:disable Style/GlobalVars

    status.exited? ? status.success? : nil
  end

  def perform_with_output(cmd)
    readers, writers = 2.times.map { IO.pipe }.transpose
    pid = spawn_captured_process(cmd, writers)
    captured_output = drain_captured_output(readers, determine_command_output_mode)
    _, status = Process.wait2(pid)
    reaped = true
    { output: captured_output, success: status.exited? && status.success? }
  ensure
    [*readers, *writers].compact.each { |pipe| pipe.close unless pipe.closed? }
    $child_pids.delete(pid) if reaped # rubocop:disable Style/GlobalVars
  end

  def spawn_captured_process(cmd, writers)
    validate_argv!(cmd)
    pid = Process.spawn(*cmd, out: writers.fetch(0), err: writers.fetch(1))
    $child_pids << pid # rubocop:disable Style/GlobalVars
    writers.each(&:close)
    pid
  end

  def drain_captured_output(readers, output_mode)
    stream_roles = { readers.fetch(0) => :stdout, readers.fetch(1) => :stderr }
    pending_readers = readers.dup
    captured_output = +""

    until pending_readers.empty?
      IO.select(pending_readers).first.each do |reader|
        drain_ready_output(reader, stream_roles.fetch(reader), pending_readers, captured_output, output_mode)
      end
    end

    captured_output
  end

  def drain_ready_output(reader, stream_role, pending_readers, captured_output, output_mode)
    chunk = reader.read_nonblock(4096)
    captured_output << chunk
    return if output_mode == :none || (stream_role == :stdout && output_mode != :all)

    stream = stream_role == :stdout ? $stdout : $stderr
    stream.write(chunk)
    stream.flush
  rescue IO::WaitReadable
    nil
  rescue EOFError
    pending_readers.delete(reader)
  end
  private :spawn_captured_process, :drain_captured_output, :drain_ready_output

  def perform!(cmd, output_mode: nil, sensitive_data_pattern: nil)
    success = perform(cmd, output_mode: output_mode, sensitive_data_pattern: sensitive_data_pattern)
    success || Shell.abort("Command exited with non-zero status.")
  end

  def perform_yaml(cmd, timeout_seconds: nil, **spawn_options)
    validate_argv!(cmd)
    Shell.debug("CMD", Shellwords.join(cmd))

    result = Shell.cmd(*cmd, timeout_seconds: timeout_seconds, **spawn_options)
    YAML.safe_load(result[:output], permitted_classes: [Time]) if result[:success]
  end

  def perform_yaml!(cmd)
    perform_yaml(cmd) || Shell.abort("Command exited with non-zero status.")
  end

  def gvc_org_args
    ["--gvc", gvc, "--org", org]
  end

  def validate_argv!(cmd)
    return if cmd.is_a?(Array) && cmd.length >= 2

    raise ArgumentError, "Commands must be argv arrays with at least two elements."
  end
end
