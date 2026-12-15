# frozen_string_literal: true

require "yaml"
require "uri"

module RepoIntrospection # rubocop:disable Metrics/ModuleLength
  DEFAULT_APP_PREFIX = "my-app"
  RUBY_VERSION_DIRECTIVE_PATTERN = /^\s*ruby\s+['"\d]/
  RUBY_VERSION_DIRECTIVE_PREFIX = /^\s*ruby\s+/

  # Pure string → version-string extractor. Strips a leading `ruby-` prefix and returns
  # the first `MAJOR.MINOR[.PATCH]` found in the source, or nil.
  def self.parse_ruby_version_string(source)
    normalized = source.strip.sub(/\Aruby-/, "")
    normalized[/\d+\.\d+(?:\.\d+)?/]
  end

  # Returns the first Ruby version string the repo declares, checked in the order Bundler
  # itself uses: `.ruby-version`, then `.tool-versions`, then `Gemfile`. Returns nil when
  # no source declares a version. Both `Command::Generator` and `GithubFlowReadinessService`
  # call into this so a future format change (e.g. `.tool-versions`) only updates here.
  def self.inferred_ruby_version_string(root)
    ruby_version_from_ruby_version_file(root) ||
      ruby_version_from_tool_versions(root) ||
      ruby_version_from_gemfile(root)
  end

  def self.ruby_version_from_ruby_version_file(root)
    path = File.join(root, ".ruby-version")
    return unless File.file?(path)

    parse_ruby_version_string(File.read(path, encoding: "UTF-8"))
  end

  def self.ruby_version_from_tool_versions(root)
    path = File.join(root, ".tool-versions")
    return unless File.file?(path)

    ruby_line = File.readlines(path, chomp: true, encoding: "UTF-8")
                    .find { |line| line.match?(RUBY_VERSION_DIRECTIVE_PREFIX) }
    return unless ruby_line

    parse_ruby_version_string(ruby_line.sub(RUBY_VERSION_DIRECTIVE_PREFIX, ""))
  end

  def self.ruby_version_from_gemfile(root)
    path = File.join(root, "Gemfile")
    return unless File.file?(path)

    ruby_lines = File.readlines(path, chomp: true, encoding: "UTF-8").grep(RUBY_VERSION_DIRECTIVE_PREFIX)
    ruby_line = ruby_lines.find { |line| line.match?(RUBY_VERSION_DIRECTIVE_PATTERN) }
    warn_dynamic_ruby_directive if ruby_lines.any? && ruby_line.nil?
    return unless ruby_line

    parse_ruby_version_string(ruby_line.sub(RUBY_VERSION_DIRECTIVE_PREFIX, ""))
  end

  def self.warn_dynamic_ruby_directive
    return unless ENV["CPFLOW_DEBUG"]

    warn "cpflow: Gemfile has a dynamic `ruby` directive; falling back to the default Ruby version"
  end

  # Returns a Control Plane-safe app prefix derived from the basename of `root`:
  # lower-cased, with non-alphanumeric runs collapsed to dashes and stripped from
  # the ends. Falls back to DEFAULT_APP_PREFIX when the result is empty.
  def self.inferred_app_prefix(root)
    sanitized = File.basename(root)
                    .downcase
                    .gsub(/[^a-z0-9]+/, "-")
                    .gsub(/\A-+|-+\z/, "")

    sanitized.empty? ? DEFAULT_APP_PREFIX : sanitized
  end

  # Returns true if `config/database.yml` under `root` configures SQLite for production.
  # YAML merge keys such as `<<: *default` are resolved by safe_load, so only the
  # final production hash should be inspected.
  def self.sqlite_database_in_production?(root)
    path = File.join(root, "config/database.yml")
    return false unless File.file?(path)

    parsed = safe_load_database_yml(File.read(path, encoding: "UTF-8"))
    return false unless parsed.is_a?(Hash)

    production = parsed["production"]
    return false unless production.is_a?(Hash)

    sqlite_database_config?(production)
  end

  # Returns literal SQLite database paths from the production configuration.
  # Dynamic ERB values are intentionally omitted because the generator cannot
  # safely redirect a path that is only known at runtime.
  def self.sqlite_database_paths_in_production(root)
    path = File.join(root, "config/database.yml")
    return [] unless File.file?(path)

    parsed = safe_load_database_yml(File.read(path, encoding: "UTF-8"))
    production = parsed.is_a?(Hash) ? parsed["production"] : nil
    return [] unless production.is_a?(Hash) && sqlite_database_config?(production)

    database_connection_configs(production).filter_map do |config|
      sqlite_database_path(config)
    end.uniq
  end

  def self.unresolved_sqlite_database_paths_in_production?(root)
    path = File.join(root, "config/database.yml")
    return false unless File.file?(path)

    parsed = safe_load_database_yml(File.read(path, encoding: "UTF-8"))
    production = parsed.is_a?(Hash) ? parsed["production"] : nil
    return false unless production.is_a?(Hash) && sqlite_database_config?(production)

    database_connection_configs(production).any? do |config|
      sqlite_database_path(config).nil? && !sqlite_in_memory_database_config?(config)
    end
  end

  def self.dynamic_database_url_in_production?(root)
    path = File.join(root, "config/database.yml")
    return false unless File.file?(path)

    parsed = safe_load_database_yml(File.read(path, encoding: "UTF-8"))
    production = parsed.is_a?(Hash) ? parsed["production"] : nil
    return false unless production.is_a?(Hash)

    database_connection_configs(production).any? do |config|
      url = config["url"]
      url.is_a?(String) && url.include?("__erb__") && !sqlite_database_url?(url)
    end
  end

  # Determines whether a database config hash uses SQLite. Handles both
  # the single-database shape (top-level `adapter`/`url`) and Rails 6.1+ multi-database
  # shape where each connection sits one level deeper (`primary:`, `cache:`, etc.).
  # Returns false on any explicit non-SQLite adapter so a mixed config (e.g. Postgres
  # primary + SQLite cache) keeps the Postgres scaffold rather than a volume scaffold.
  def self.sqlite_database_config?(config)
    return false unless config.is_a?(Hash)

    direct_result = direct_sqlite_database_config?(config)
    return direct_result unless direct_result.nil?

    nested_sqlite_database_config?(config)
  end

  # Returns true/false when a direct `url` or `adapter` key is conclusive, or nil
  # when neither key is present so the caller can check nested sub-configs.
  # rubocop:disable Style/ReturnNilInPredicateMethodDefinition -- ternary nil/true/false is load-bearing for the caller
  def self.direct_sqlite_database_config?(config)
    url = config["url"]
    if url.is_a?(String) && !url.strip.empty?
      if url.include?("__erb__")
        return true if sqlite_database_url?(url)

        return sqlite_adapter_in_hash?(config)
      end

      return sqlite_database_url?(url)
    end

    return sqlite_adapter_in_hash?(config) if config["adapter"].is_a?(String)

    nil
  end
  # rubocop:enable Style/ReturnNilInPredicateMethodDefinition

  def self.nested_sqlite_database_config?(config)
    # In Rails multi-database configs, hash values with adapter/url keys are named
    # connections such as primary:, cache:, or queue:. Scalar and incidental hash
    # settings are ignored.
    sub_configs = config.values.select { |value| database_connection_config?(value) }
    return false if sub_configs.empty?

    sub_configs.all? { |sub| sqlite_database_config?(sub) }
  end

  def self.database_connection_config?(config)
    config.is_a?(Hash) && (config.key?("adapter") || config.key?("url"))
  end

  def self.database_connection_configs(config)
    return [config] unless direct_sqlite_database_config?(config).nil?

    config.values.select { |value| database_connection_config?(value) }
  end

  def self.sqlite_database_path(config)
    return if sqlite_in_memory_database_config?(config)

    url = config["url"]
    if url.is_a?(String) && !url.strip.empty?
      return sqlite_database_path_from_url(url) if sqlite_database_url?(url)

      return
    end

    database = config["database"]
    database.strip if literal_database_path?(database)
  end

  def self.sqlite_database_path_from_url(url)
    parser = URI::RFC2396_Parser.new
    uri = parser.parse(url.strip)
    encoded_path = uri.opaque ? uri.opaque.split("?", 2).first : uri.path
    encoded_path = sqlite_file_uri_path(encoded_path, parser)
    parser.unescape(encoded_path) if literal_database_path?(encoded_path)
  rescue URI::InvalidURIError
    nil
  end

  def self.sqlite_file_uri_path(path, parser)
    return path unless path&.downcase&.start_with?("file:")

    uri = parser.parse(path)
    uri.opaque || uri.path
  end

  def self.sqlite_in_memory_database_config?(config)
    value = config["url"] || config["database"]
    return false unless value.is_a?(String)

    identifier = value.strip.sub(/\Asqlite3?:/i, "")
    encoded_path, query = identifier.split("?", 2)
    path = URI::RFC2396_Parser.new.unescape(encoded_path)
    path == ":memory:" || path == "file::memory:" || memory_mode_query?(query)
  end

  def self.memory_mode_query?(query)
    query.to_s.split("&").any? do |pair|
      key, value = pair.split("=", 2)
      key.casecmp?("mode") && value&.casecmp?("memory")
    end
  end

  def self.literal_database_path?(value)
    value.is_a?(String) && !value.strip.empty? && !value.include?("__erb__")
  end

  def self.safe_load_database_yml(raw_contents)
    # ERB conditionals can change YAML structure, so avoid guessing. Output-only
    # ERB is stubbed as a scalar so common Rails defaults like `pool: <%= ... %>`
    # still parse, but control-flow ERB returns unknown. `<%- ... %>` is a
    # whitespace-trimming code tag, not an output tag, so treat it as unknown too.
    # Callers treat unknown as non-SQLite and
    # emit the default Postgres scaffold rather than guessing wrong.
    return nil if raw_contents.match?(/<%(?![=#])/m)

    stubbed = raw_contents.gsub(/<%=.*?%>/m, "__erb__").gsub(/<%#.*?%>/m, "")
    YAML.safe_load(stubbed, aliases: true, permitted_classes: [Symbol])
  rescue Psych::SyntaxError
    nil
  end

  def self.sqlite_adapter_in_hash?(config)
    return false unless config.is_a?(Hash)

    adapter = config["adapter"]
    adapter.is_a?(String) && adapter.strip.start_with?("sqlite3")
  end

  def self.sqlite_database_url?(url)
    url.strip.downcase.start_with?("sqlite:", "sqlite3:")
  end
end
