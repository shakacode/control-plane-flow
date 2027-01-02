# frozen_string_literal: true

require_relative "public_repo_policy"

module GithubFlowReadiness
  Result = Struct.new(:status, :message, keyword_init: true)

  # Each check class accepts the host service in its initializer (so it can reach the
  # shared lockfile parser, HTTP version cache, etc.), exposes a single `call` method,
  # and returns either a `Result`, an array of `Result`s, or `nil` (skipped). Adding
  # a new check is "create a class with `call` and register it in
  # `GithubFlowReadinessService::CHECKS`".
  module Checks
    class Base
      def initialize(service)
        @service = service
      end

      private

      attr_reader :service

      def root_path
        service.root_path
      end

      def pass(message)
        Result.new(status: :pass, message: message)
      end

      def fail_result(message)
        Result.new(status: :fail, message: message)
      end

      def warn_result(message)
        Result.new(status: :warn, message: message)
      end

      def info_result(message)
        Result.new(status: :info, message: message)
      end

      def format_path_list(paths)
        paths.map { |path| "`#{path}`" }.join(", ")
      end

      def first_existing_path(paths)
        paths.find { |relative_path| root_path.join(relative_path).file? }
      end

      def missing_paths_for(paths)
        paths.reject { |relative_path| root_path.join(relative_path).file? }
      end
    end

    class RailsApp < Base
      REQUIRED_PATHS = ["Gemfile", "bin/rails", "config/application.rb", "config.ru"].freeze

      def call
        missing = missing_paths_for(REQUIRED_PATHS)
        return pass("Rails app scaffold found (#{format_path_list(REQUIRED_PATHS)}).") if missing.empty?

        fail_result("Missing Rails runtime scaffold: #{format_path_list(missing)}.")
      end
    end

    class RubyVersion < Base
      # Oldest Ruby line still receiving security backports (ruby-lang.org/en/downloads/branches/).
      # Bump this constant when the upstream list drops the 3.3 series.
      THRESHOLD = Gem::Version.new("3.3.0")

      def call
        version = service.inferred_ruby_version
        return warn_result("Could not determine the app Ruby version.") unless version
        return pass("Ruby #{version} is modern enough for rollout.") if version >= THRESHOLD

        fail_result("Ruby #{version} is legacy. Upgrade the repo toolchain before adding the GitHub flow.")
      end
    end

    class BundlerVersion < Base
      THRESHOLD = Gem::Version.new("2.0.0")

      def call
        version = service.lockfile_bundler_version
        return warn_result("Could not determine the Bundler version from `Gemfile.lock`.") unless version
        return pass("Bundler #{version} is modern enough for rollout.") if version >= THRESHOLD

        fail_result("Bundler #{version} is legacy. Upgrade the repo toolchain before adding the GitHub flow.")
      end
    end

    class Dockerfile < Base
      PATHS = ["Dockerfile", ".controlplane/Dockerfile"].freeze

      def call
        path = first_existing_path(PATHS)
        return pass("Found production Dockerfile at `#{path}`.") if path

        fail_result(
          "No production Dockerfile found at `Dockerfile` or `.controlplane/Dockerfile`. " \
          "Add and validate one before generating the Control Plane GitHub flow."
        )
      end
    end

    class SqliteProduction < Base
      def call
        return unless service.sqlite_database_in_production?
        return if service.dynamic_database_url_in_production?

        info_result(
          "Production database config uses SQLite. `cpflow generate` will scaffold " \
          "persistent SQLite data and Active Storage volumes."
        )
      end
    end

    # `bin/test-cpflow-github-flow` runs readiness first, so this also reaches the validator
    # without changing it. A changed validator would block the next `update-github-actions`.
    class WorkflowVersions < Base
      def call
        pins = WorkflowPins.new(service.root_path)
        [older_result(pins.older), newer_result(pins.newer), unknown_result(pins.unknown)].compact
      end

      private

      def older_result(workflows)
        return if workflows.empty?

        warn_result(
          "Workflows older than the installed cpflow #{Cpflow::VERSION}: #{list(workflows)}. " \
          "Run `cpflow update-github-actions` to see the command that updates them."
        )
      end

      def newer_result(workflows)
        return if workflows.empty?

        warn_result(
          "Workflows newer than the installed cpflow #{Cpflow::VERSION}: #{list(workflows)}. Update the cpflow gem."
        )
      end

      def unknown_result(names)
        return if names.empty?

        info_result("Could not tell which cpflow release these workflows pin: #{names.join(', ')}.")
      end

      def list(workflows)
        workflows.map { |name, version| "#{name} (#{version})" }.join(", ")
      end
    end

    class PublicRepoWorkflowEvents < Base
      def call
        affected = PublicRepoPolicy.affected_workflows(root_path)
        return nil if affected.empty?

        repo = service.github_origin_repository
        return nil unless repo && service.fetch_github_repository_visibility(repo) == "public"

        policies = service.fetch_github_actions_policies(repo)
        return unreadable_policies_warning(repo, affected.keys) if policies.nil?

        results_for_evaluation(repo, affected.keys, PublicRepoPolicy.evaluate_policies(policies, affected))
      end

      private

      def results_for_evaluation(repo, workflow_paths, evaluation)
        missing_prt = evaluation[:missing_pull_request_target]
        missing_other = evaluation[:missing_other_events]
        return passing_result(repo, workflow_paths) if missing_prt.empty? && missing_other.empty?

        [
          missing_prt_warning(repo, missing_prt),
          missing_other_events_warning(repo, missing_other)
        ].compact
      end

      def passing_result(repo, workflow_paths)
        pass(
          "Public repository `#{repo}` has an active repository Actions policy allowing `pull_request_target` " \
          "for #{format_workflow_names(workflow_paths)} (organization-level policies are not checked)."
        )
      end

      def unreadable_policies_warning(repo, workflow_paths)
        warn_result(
          "Public repository `#{repo}` uses `pull_request_target` in #{format_workflow_names(workflow_paths)}, " \
          "and repository Actions policies could not be inspected with current permissions. GitHub blocks " \
          "`pull_request_target` by default in public repositories; ensure an active Actions policy allows " \
          "those workflows and their events. See #{PublicRepoPolicy::DOCS_URL}."
        )
      end

      def missing_prt_warning(repo, workflow_paths)
        return nil if workflow_paths.empty?

        warn_result(
          "Public repository `#{repo}` active repository Actions policies do not allow `pull_request_target` " \
          "for #{format_workflow_names(workflow_paths)} (every matching policy must include it; " \
          "organization-level policies are not checked). GitHub blocks `pull_request_target` by default " \
          "in public repositories; see #{PublicRepoPolicy::DOCS_URL}."
        )
      end

      def missing_other_events_warning(repo, missing_other)
        return nil if missing_other.empty?

        details = missing_other.map do |path, events|
          "`#{File.basename(path)}` (#{events.map { |event| "`#{event}`" }.join(', ')})"
        end.join("; ")

        warn_result(
          "Public repository `#{repo}` has an Actions policy allowing `pull_request_target` that omits " \
          "other events used by #{details}. Because `restrict_action_events` is an allowlist, include every " \
          "event those workflows use; see #{PublicRepoPolicy::DOCS_URL}."
        )
      end

      def format_workflow_names(workflow_paths)
        format_path_list(workflow_paths.map { |path| File.basename(path) })
      end
    end

    class GemSources < Base
      def call
        non_public = service.gem_dependencies.reject { |dep| service.public_rubygems_dependency?(dep) }
        return pass("All direct Ruby gems resolve from public RubyGems sources.") if non_public.empty?

        names = non_public.map { |dep| dep[:name] }.sort
        warn_result(
          "Direct Ruby dependencies using git/path or non-public gem sources need manual review: " \
          "#{names.map { |name| "`#{name}`" }.join(', ')}."
        )
      end
    end

    class GemExactPins < Base
      def call
        service.exact_pin_registry_result(service.rubygems_registry_check)
      end
    end

    class NpmExactPins < Base
      def call
        return service.package_json_parse_error_result if service.package_json_parse_error

        service.exact_pin_registry_result(service.npm_registry_check)
      end
    end
  end
end
