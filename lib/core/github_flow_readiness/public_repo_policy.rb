# frozen_string_literal: true

require "date"
require "open3"
require "pathname"
require "uri"
require "yaml"

module GithubFlowReadiness
  # Inspects whether a repository's cpflow workflows rely on `pull_request_target`
  # and evaluates GitHub repository Actions policies against those workflows.
  module PublicRepoPolicy
    DOCS_URL = "https://github.com/shakacode/control-plane-flow/blob/main/" \
               "docs/ci-automation.md#allow-review-app-events-in-public-repositories"
    PULL_REQUEST_TARGET = "pull_request_target"
    GITHUB_SLUG_SEGMENT = /\A[A-Za-z0-9_.-]+\z/
    SCP_GITHUB_REMOTE = %r{\A(?:[^@/\s]+@)?github\.com:([^/\s]+)/([^/\s]+?)(?:\.git)?/?\z}i
    GIT_ISOLATION_ENV = { "GIT_DIR" => nil, "GIT_WORK_TREE" => nil, "GIT_COMMON_DIR" => nil }.freeze

    module_function

    def origin_repository(root_path)
      root = Pathname.new(root_path)
      return nil unless root.join(".git").exist?

      stdout, status = read_origin_remote(root)
      status.success? ? parse_github_repository(stdout.strip) : nil
    rescue Errno::ENOENT
      nil
    end

    def parse_github_repository(url)
      return nil unless url.is_a?(String) && !url.strip.empty?

      owner, repo = extract_github_owner_and_repo(url.strip)
      return nil unless valid_slug_segment?(owner) && valid_slug_segment?(repo)

      "#{owner}/#{repo}"
    end

    # Returns `{ ".github/workflows/<name>" => [events...] }` for cpflow workflows
    # that declare `pull_request_target`. When generated cpflow workflows already
    # exist in the repo, only those files are inspected; otherwise the shipped
    # templates are inspected as a pre-rollout check.
    def affected_workflows(root_path)
      source_dir, names = workflow_source(Pathname.new(root_path))

      names.each_with_object({}) do |name, affected|
        events = workflow_events(source_dir.join(name))
        affected[".github/workflows/#{name}"] = events if events.include?(PULL_REQUEST_TARGET)
      end
    end

    def evaluate_policies(policies, affected_workflows)
      Evaluator.new(policies).evaluate(affected_workflows)
    end

    def read_origin_remote(root)
      Open3.capture2(
        GIT_ISOLATION_ENV,
        "git", "-C", root.to_s, "config", "--local", "--get", "remote.origin.url",
        err: File::NULL
      )
    end
    private_class_method :read_origin_remote

    def workflow_source(root)
      workflow_names = Command::GenerateGithubActions.workflow_names
      existing_dir = root.join(".github/workflows")
      existing_files = workflow_names.select { |name| existing_dir.join(name).file? }
      return [existing_dir, existing_files] if existing_files.any?

      [Cpflow.root_path.join("lib/github_flow_templates/.github/workflows"), workflow_names]
    end
    private_class_method :workflow_source

    def extract_github_owner_and_repo(url)
      match = url.match(SCP_GITHUB_REMOTE)
      return [match[1], match[2]] if match

      extract_uri_owner_and_repo(URI.parse(url))
    rescue URI::InvalidURIError
      nil
    end
    private_class_method :extract_github_owner_and_repo

    def extract_uri_owner_and_repo(uri)
      return nil unless %w[http https ssh].include?(uri.scheme&.downcase) && uri.host&.casecmp?("github.com")

      segments = uri.path.to_s.sub(%r{\A/+}, "").sub(%r{/+\z}, "").split("/")
      return nil unless segments.length == 2

      [segments[0], segments[1].sub(/\.git\z/i, "")]
    end
    private_class_method :extract_uri_owner_and_repo

    def valid_slug_segment?(segment)
      segment.is_a?(String) && !%w[. ..].include?(segment) && segment.match?(GITHUB_SLUG_SEGMENT)
    end
    private_class_method :valid_slug_segment?

    def workflow_events(path)
      return [] unless path.file?

      document = YAML.safe_load(
        path.read(encoding: "UTF-8").scrub,
        permitted_classes: [Date, Symbol, Time],
        aliases: true
      )
      return [] unless document.is_a?(Hash)

      # YAML 1.1 (Psych) parses unquoted `on:` as boolean `true`.
      normalize_events(document.key?("on") ? document["on"] : document[true])
    rescue Psych::Exception, SystemCallError
      []
    end
    private_class_method :workflow_events

    def normalize_events(triggers)
      case triggers
      when String then [triggers]
      when Array then triggers.grep(String).uniq
      when Hash then triggers.keys.map(&:to_s).uniq
      else []
      end
    end
    private_class_method :normalize_events

    class Evaluator
      RESTRICT_EVENTS_RULE = "restrict_action_events"
      GLOB_FLAGS = File::FNM_PATHNAME | File::FNM_EXTGLOB | File::FNM_DOTMATCH
      WILDCARD_PATTERNS = %w[~ALL **].freeze

      def initialize(policies)
        @active_policies = Array(policies).select { |policy| policy.is_a?(Hash) && policy["enforcement"] == "active" }
      end

      def evaluate(affected_workflows)
        missing_prt = []
        missing_other = {}

        affected_workflows.each do |workflow_path, declared_events|
          evaluate_workflow(workflow_path, declared_events, missing_prt, missing_other)
        end

        { missing_pull_request_target: missing_prt, missing_other_events: missing_other }
      end

      private

      attr_reader :active_policies

      def evaluate_workflow(workflow_path, declared_events, missing_prt, missing_other)
        rules = matching_event_rules(workflow_path)
        return missing_prt << workflow_path if rules.empty?

        allowed = rules.map { |rule| Array(rule.dig("parameters", "allowed_events")).map(&:to_s) }.reduce(:&)
        return missing_prt << workflow_path unless allowed.include?(PULL_REQUEST_TARGET)

        omitted = (declared_events - [PULL_REQUEST_TARGET]) - allowed
        missing_other[workflow_path] = omitted if omitted.any?
      end

      def matching_event_rules(workflow_path)
        active_policies.select { |policy| policy_matches_path?(policy, workflow_path) }
                       .flat_map { |policy| restrict_event_rules(policy) }
      end

      def restrict_event_rules(policy)
        Array(policy["rules"]).select { |rule| rule.is_a?(Hash) && rule["type"] == RESTRICT_EVENTS_RULE }
      end

      def policy_matches_path?(policy, workflow_path)
        condition = workflow_path_condition(policy)
        return condition if [true, false].include?(condition)

        included = included_in_condition?(condition["include"], workflow_path)
        excludes = Array(condition["exclude"]).grep(String)

        included && excludes.none? { |pattern| path_matches?(pattern, workflow_path) }
      end

      def included_in_condition?(include_value, workflow_path)
        return false unless include_value.is_a?(Array)
        return true if include_value.empty?

        include_value.grep(String).any? { |pattern| path_matches?(pattern, workflow_path) }
      end

      def workflow_path_condition(policy)
        conditions = policy["conditions"]
        return true if conditions.nil?
        return false unless conditions.is_a?(Hash)

        workflow_condition = conditions["workflow_path"]
        return true if workflow_condition.nil?

        workflow_condition.is_a?(Hash) ? workflow_condition : false
      end

      def path_matches?(pattern, workflow_path)
        return true if WILDCARD_PATTERNS.include?(pattern)

        File.fnmatch?(normalize_workflow_path(pattern), normalize_workflow_path(workflow_path), GLOB_FLAGS)
      end

      def normalize_workflow_path(path)
        path.sub(%r{\A(?:\./|/)}, "")
      end
    end
  end
end
