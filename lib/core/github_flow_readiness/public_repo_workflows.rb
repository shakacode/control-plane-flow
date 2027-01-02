# frozen_string_literal: true

require "date"
require "open3"
require "pathname"
require "uri"
require "yaml"

module GithubFlowReadiness
  # Identifies whether a repository's cpflow workflows rely on `pull_request_target`
  # and resolves its `github.com` origin repository slug from local git config.
  module PublicRepoWorkflows
    DOCS_URL = "https://github.com/shakacode/control-plane-flow/blob/main/" \
               "docs/ci-automation.md#allow-review-app-events-in-public-repositories"
    PULL_REQUEST_TARGET = "pull_request_target"
    GITHUB_SLUG_SEGMENT = /\A[A-Za-z0-9_.-]+\z/
    SCP_GITHUB_REMOTE = %r{\A(?:[^@/\s]+@)?github\.com:([^/\s]+)/([^/\s]+?)(?:\.git)?/?\z}i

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

    # Returns workflow basenames that declare `pull_request_target`. When generated
    # cpflow workflows already exist in the repo, only those files are inspected;
    # otherwise the shipped templates are inspected as a pre-rollout check.
    def affected_workflows(root_path)
      source_dir, names = workflow_source(Pathname.new(root_path))
      names.select { |name| workflow_events(source_dir.join(name)).include?(PULL_REQUEST_TARGET) }
    end

    def read_origin_remote(root)
      env = {
        "GIT_DIR" => nil,
        "GIT_WORK_TREE" => nil,
        "GIT_COMMON_DIR" => nil,
        "GIT_CEILING_DIRECTORIES" => root.dirname.to_s
      }
      Open3.capture2(env, "git", "-C", root.to_s, "config", "--local", "--get", "remote.origin.url", err: File::NULL)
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
  end
end
