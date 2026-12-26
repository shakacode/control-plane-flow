# frozen_string_literal: true

require_relative "../core/disposable_postgres_helpers"

module Command
  class ApplyTemplate < Base # rubocop:disable Metrics/ClassLength
    NAME = "apply-template"
    USAGE = "apply-template TEMPLATE [TEMPLATE] ... [TEMPLATE]"
    REQUIRES_ARGS = true
    OPTIONS = [
      app_option(required: true),
      location_option,
      skip_confirm_option,
      add_app_identity_option,
      preserve_existing_runtime_option,
      bootstrap_image_option,
      exclude_secret_template_option,
      exclude_policy_template_option
    ].freeze
    DESCRIPTION = "Applies application-specific configs from templates"
    LONG_DESCRIPTION = <<~DESC
      - Applies application-specific configs from templates (e.g., for every review-app)
      - Publishes (creates or updates) those at Control Plane infrastructure
      - Picks templates from the `.controlplane/templates` directory
      - Templates are ordinary Control Plane templates but with variable preprocessing
      - Use `--preserve-existing-runtime` to retain each workload container's configured app image, even when the workload is unready, and skip existing secret resources entirely while applying other template changes
      - Use `--exclude-secret-template NAME` and `--exclude-policy-template NAME` to exclude exact named templates without changing workload image handling
      - Missing or invalid workload images use only an unambiguous app image from ready workloads; refresh fails before applying templates when no safe fallback exists
      - With `--preserve-existing-runtime`, use `--bootstrap-image APP:NUMBER_FULL_COMMIT_SHA` to initialize missing or own-app placeholder images from an explicitly verified registry image; valid configured images remain unchanged and foreign images are rejected

      **Preprocessed template variables:**

      ```
      {{APP_ORG}}           - organization name
      {{APP_NAME}}          - GVC/app name
      {{APP_LOCATION}}      - location, per YML file, ENV, or command line arg
      {{APP_LOCATION_LINK}} - full link for location, ready to be used for the value of `staticPlacement.locationLinks` in the templates
      {{APP_IMAGE}}         - latest app image
      {{APP_IMAGE_LINK}}    - full link for latest app image, ready to be used for the value of `containers[].image` in the templates
      {{APP_IDENTITY}}      - default identity
      {{APP_IDENTITY_LINK}} - full link for identity, ready to be used for the value of `identityLink` in the templates
      {{APP_SECRETS}}       - app secret dictionary name
      {{APP_SECRETS_POLICY}} - app secret policy name
      {{SHARED_SECRET_<NAME>}} - shared secret dictionary name from `shared_secret_grants`
      ```
    DESC
    EXAMPLES = <<~EX
      ```sh
      # Applies single template.
      cpflow apply-template redis -a $APP_NAME

      # Applies several templates (practically creating full app).
      cpflow apply-template app postgres redis rails -a $APP_NAME
      ```
    EX
    VALIDATIONS = %w[config templates].freeze

    def call(&) # rubocop:disable Metrics/MethodLength
      @bootstrap_image = BootstrapImage.resolve(config, cp, preserving: config.options[:preserve_existing_runtime])
      @template_parser = TemplateParser.new(self)
      @names_to_filenames = config.args.to_h do |name|
        [name, @template_parser.template_filename(name)]
      end

      ensure_templates!

      @created_items = []
      @failed_templates = []
      @skipped_templates = []

      templates = @template_parser.parse(@names_to_filenames.values)
      templates = filter_existing_resources(templates)
      DisposablePostgresHelpers.new(config, cp).prepare_templates!(templates)
      pending_templates = confirm_templates(templates)
      add_app_identity_template(pending_templates) if config.options[:add_app_identity]
      apply_templates(pending_templates, &)

      print_created_items
      print_failed_templates
      print_skipped_templates

      exit(ExitCode::ERROR_DEFAULT) if @failed_templates.any?
    end

    private

    def apply_templates(templates)
      if block_given?
        prerequisites, templates = split_at_first_workload(templates)
        prerequisites.each { |template| apply_template(template) }
        return if @failed_templates.any?

        yield
      end
      templates.each { |template| apply_template(template) }
    end

    def split_at_first_workload(templates)
      # Keep the configured order up to the first workload, including identity dependencies.
      first = templates.index { |template| template["kind"] == "workload" } || templates.size
      late_prerequisites, rest = templates.drop(first).partition { |template| grant_prerequisite?(template) }
      [templates.take(first) + late_prerequisites, rest]
    end

    def grant_prerequisite?(template)
      %w[gvc agent cloudaccount group serviceaccount identity secret].include?(template["kind"]) ||
        (template["kind"] == "policy" && template["targetKind"] == "secret")
    end

    def filter_existing_resources(templates)
      templates = preserve_existing_runtime(templates) if config.options[:preserve_existing_runtime]
      templates = exclude_named_template(templates, :exclude_secret_template, "secret")
      exclude_named_template(templates, :exclude_policy_template, "policy")
    end

    def exclude_named_template(templates, option, kind)
      name = config.options[option]
      return templates unless name
      raise "--#{option.to_s.tr('_', '-')} requires a #{kind} name." if name.empty?

      templates.filter_map do |template|
        if template["kind"] == kind && template["name"] == name
          report_skipped(template)
          next
        end

        template
      end
    end

    def template_kind(template)
      case template["kind"]
      when "gvc"
        "app"
      else
        template["kind"]
      end
    end

    def ensure_templates!
      missing_templates = @names_to_filenames.reject { |_, filename| File.exist?(filename) }
      return if missing_templates.empty?

      missing_templates_str = missing_templates.map do |name, filename|
        "  - #{name} (#{filename})"
      end.join("\n")
      progress.puts("#{Shell.color('Missing templates:', :red)}\n#{missing_templates_str}\n\n")

      raise "Can't find templates above, please create them."
    end

    # The confirm_* helpers below prompt the user and mutate state (@asked_for_confirmation,
    # report_skipped). `confirm_app` and `confirm_workload` return booleans but have side
    # effects, so their names intentionally lack `?` (suppressed via the inline disables
    # below). `confirm_apply` doesn't trip the cop and needs no annotation.
    def confirm_apply(message)
      return true if config.options[:yes]

      @asked_for_confirmation = true
      Shell.confirm(message)
    end

    def confirm_app(template) # rubocop:disable Naming/PredicateMethod
      app = cp.fetch_gvc(template["name"])
      return true unless app

      confirmed = confirm_apply("App '#{template['name']}' already exists, do you want to re-create it?")
      return true if confirmed

      report_skipped(template)
      false
    end

    def confirm_workload(template) # rubocop:disable Naming/PredicateMethod
      workload = fetch_workload(template["name"])
      return true unless workload

      confirmed = confirm_apply("Workload '#{template['name']}' already exists, do you want to re-create it?")
      return true if confirmed

      report_skipped(template)
      false
    end

    def confirm_templates(templates) # rubocop:disable Metrics/MethodLength
      @asked_for_confirmation = false

      pending_templates = templates.select do |template|
        case template["kind"]
        when "gvc"
          confirm_app(template)
        when "workload"
          confirm_workload(template)
        else
          true
        end
      end

      progress.puts if @asked_for_confirmation

      pending_templates
    end

    def preserve_existing_runtime(templates)
      cache_existing_workloads(templates)
      ready_fallback_image = @bootstrap_image || unambiguous_ready_app_image

      skip_existing_secret_resources(templates).each do |template|
        preserve_workload_images(template, ready_fallback_image) if template["kind"] == "workload"
      end
    end

    def skip_existing_secret_resources(templates)
      templates.filter_map do |template|
        if template["kind"] == "secret" && cp.fetch_secret(template["name"])
          report_skipped(template)
          next
        end

        template
      end
    end

    def cache_existing_workloads(templates)
      template_names = templates.filter_map { |template| template["name"] if template["kind"] == "workload" }
      workloads = cp.fetch_workloads
      cp.fetch_gvc! unless workloads
      @existing_workloads = Array(workloads.fetch("items")).to_h do |workload|
        [workload.fetch("name"), workload]
      end
      template_names.each { |name| @existing_workloads[name] = nil unless @existing_workloads.key?(name) }
    end

    def fetch_workload(name)
      return @existing_workloads[name] if @existing_workloads&.key?(name)

      cp.fetch_workload(name)
    end

    def unambiguous_ready_app_image
      app_images = ready_existing_app_workloads.flat_map do |workload|
        Array(workload.dig("spec", "containers")).filter_map do |container|
          container["image"] if deployable_app_image?(container["image"])
        end
      end
      image_prefix = "/org/#{config.org}/image/"
      canonical_images = app_images.map { |image| image.delete_prefix(image_prefix) }
      app_images.first if canonical_images.uniq.one?
    end

    def ready_existing_app_workloads
      @existing_workloads.values.compact.filter_map do |workload|
        next unless Array(workload.dig("spec", "containers")).any? do |container|
          deployable_app_image?(container["image"])
        end

        workload = workload_with_readiness(workload)
        workload if workload_ready?(workload)
      end
    end

    def preserve_workload_images(template, ready_fallback_image) # rubocop:disable Metrics/MethodLength
      existing_workload = fetch_workload(template["name"])
      existing_containers = Array(existing_workload&.dig("spec", "containers"))
                            .to_h { |container| [container["name"], container] }

      Array(template.dig("spec", "containers")).each do |container|
        next unless app_image?(container["image"])

        existing_image = existing_containers.dig(container["name"], "image")
        preserved_image = preserved_image(existing_image, ready_fallback_image)
        unless preserved_image
          raise "Cannot safely refresh app image for workload '#{template['name']}' " \
                "without a valid existing workload image or an unambiguous ready fallback image."
        end

        container["image"] = preserved_image
      end
    end

    def preserved_image(existing_image, ready_fallback_image)
      return existing_image if deployable_app_image?(existing_image)

      raise "Cannot bootstrap a foreign workload image." if @bootstrap_image && !bootstrap_placeholder?(existing_image)

      ready_fallback_image
    end

    def bootstrap_placeholder?(image)
      return true if image.to_s.empty?

      image.delete_prefix("/org/#{config.org}/image/") == "#{config.app}:#{Controlplane::NO_IMAGE_AVAILABLE}"
    end

    def workload_ready?(workload)
      workload&.dig("status", "readyLatest") == true
    end

    def workload_with_readiness(workload)
      return workload unless workload.dig("status", "readyLatest").nil?

      cp.fetch_workload_with_status(workload.fetch("name")) || workload
    end

    def app_image?(image)
      image.to_s.match?(
        %r{\A(?:/org/#{Regexp.escape(config.org)}/image/)?#{Regexp.escape(config.app)}[:@]}
      )
    end

    def deployable_app_image?(image)
      app_image?(image) && !image.to_s.end_with?(Controlplane::NO_IMAGE_AVAILABLE)
    end

    def add_app_identity_template(templates)
      app_template_index = templates.index { |template| template["kind"] == "gvc" && template["name"] == config.app }
      return unless app_template_index
      return if templates.any? { |template| template["kind"] == "identity" && template["name"] == config.identity }

      # Adding the identity template right after the app template is important since:
      # a) we can't create the identity at the beginning because the app doesn't exist yet
      # b) we also can't create it at the end because any workload templates associated with it will fail to apply
      templates.insert(app_template_index + 1, build_app_identity_hash)
    end

    def build_app_identity_hash
      {
        "kind" => "identity",
        "name" => config.identity
      }
    end

    def apply_template(template) # rubocop:disable Metrics/MethodLength
      step("Applying template for #{template_kind(template)} '#{template['name']}'", abort_on_error: false) do
        items = cp.apply_hash(template)
        unless items
          report_failure(template)
          next false
        end

        items.each do |item|
          report_success(item)
        end
        true
      end
    end

    def report_success(item)
      @created_items.push(item)
    end

    def report_failure(template)
      @failed_templates.push(template)
    end

    def report_skipped(template)
      @skipped_templates.push(template)
    end

    def print_created_items
      return unless @created_items.any?

      created = @created_items.map { |item| "  - [#{item[:kind]}] #{item[:name]}" }.join("\n")
      progress.puts("\n#{Shell.color('Created items:', :green)}\n#{created}")
    end

    def print_failed_templates
      return unless @failed_templates.any?

      failed = @failed_templates.map { |template| "  - [#{template_kind(template)}] #{template['name']}" }.join("\n")
      progress.puts("\n#{Shell.color('Failed to apply templates:', :red)}\n#{failed}")
    end

    def print_skipped_templates
      return unless @skipped_templates.any?

      skipped = @skipped_templates.map { |template| "  - [#{template_kind(template)}] #{template['name']}" }.join("\n")
      progress.puts("\n#{Shell.color('Skipped templates:', :blue)}\n#{skipped}")
    end
  end
end
