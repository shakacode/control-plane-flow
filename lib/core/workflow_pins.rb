# frozen_string_literal: true

require "yaml"

# Compares the cpflow release each generated workflow pins with the installed gem.
#
# Downstream repos often pin a commit SHA and name its release in a trailing comment
# (`@<sha> # v6.2.0`, as `bin/pin-cpflow-github-ref` writes it). Loading YAML drops that
# comment, so this walks the parsed nodes and reads the comment from each pin's source line.
class WorkflowPins
  REPOSITORY = "shakacode/control-plane-flow"
  REUSABLE_REF = %r{\A#{REPOSITORY}/[^@]+@.}
  REF_KEYS = %w[uses control_plane_flow_ref].freeze
  FULL_COMMIT_SHA = /\A[0-9a-f]{40}\z/i
  RELEASE_TAG = /\Av(\d+\.\d+\.\d+(?:[-.][0-9A-Za-z.-]+)?)\z/

  def initialize(root_path = Dir.pwd, installed: Cpflow::VERSION)
    @root_path = Pathname.new(root_path)
    @installed = Gem::Version.new(installed)
  end

  # Each returns { workflow filename => pinned Gem::Version }.
  def older
    known.select { |_name, version| version < @installed }
  end

  def newer
    known.select { |_name, version| version > @installed }
  end

  # Workflows whose release can't be read: a bare SHA, a branch, or a file that isn't valid YAML.
  def unknown
    versions.select { |_name, version| version.nil? }.keys
  end

  def commit_sha?(name)
    pins(name).any? { |ref, _label| ref.match?(FULL_COMMIT_SHA) }
  end

  private

  def known
    versions.compact
  end

  # A file is as old as its oldest pin. Workflows without a cpflow pin belong to the app.
  def versions
    @versions ||= workflow_names.reject { |name| pins(name).empty? }.to_h do |name|
      [name, pins(name).filter_map { |ref, label| release(ref, label) }.min]
    end
  end

  def workflow_names
    Command::GenerateGithubActions.workflow_names.select { |name| workflow_path(name).file? }
  end

  # Returns [ref, comment label] pairs.
  def pins(name)
    text = workflow_path(name).read(encoding: "UTF-8").scrub
    document = Psych.parse(text)
    return [] unless document

    document.grep(Psych::Nodes::Mapping).flat_map { |mapping| mapping_pins(mapping, text.lines) }
  rescue Psych::SyntaxError
    [["", nil]]
  end

  def mapping_pins(mapping, lines)
    values = scalar_values(mapping)
    nodes = values.values_at(*REF_KEYS).compact.select { |node| node.value.match?(REUSABLE_REF) }
    nodes << values["ref"] if values["repository"]&.value == REPOSITORY

    nodes.compact.map { |node| pin(node, lines[node.end_line].to_s) }
  end

  def scalar_values(mapping)
    pairs = mapping.children.each_slice(2).select { |pair| pair.all?(Psych::Nodes::Scalar) }
    pairs.to_h { |key, value| [key.value, value] }
  end

  def pin(node, line)
    ref = node.value.split("@", 2).last
    [ref, line[/#{Regexp.escape(ref)}["']?[ \t]+#[ \t]*(\S+)/, 1]]
  end

  def workflow_path(name)
    @root_path.join(".github/workflows", name)
  end

  def release(ref, label)
    tag = ref.match?(FULL_COMMIT_SHA) ? label : ref
    version = tag.to_s[RELEASE_TAG, 1]&.tr("-", ".")
    Gem::Version.new(version) if version && Gem::Version.correct?(version)
  end
end
