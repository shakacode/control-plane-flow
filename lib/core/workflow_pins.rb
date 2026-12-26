# frozen_string_literal: true

require "date"
require "yaml"

# Compares the cpflow release each generated workflow pins with the installed gem.
#
# Downstream repos often pin a commit SHA and name its release in a trailing comment
# (`@<sha> # v6.2.0`, as `bin/pin-cpflow-github-ref` writes it). Loading YAML drops comments,
# so the text is changed to `@<sha>#v6.2.0` first. That keeps each label with its own pin.
class WorkflowPins
  REPOSITORY = "shakacode/control-plane-flow"
  REUSABLE_REF = %r{\A#{REPOSITORY}/[^@]+@(.+)\z}
  # cpflow 6.0.0 kept copies of its actions in the caller's repository.
  CPFLOW_ACTION = %r{\A\./(?:\.cpflow/\.github/actions/|\.github/actions/cpflow-)}
  FULL_COMMIT_SHA = /\A[0-9a-f]{40}(?:#|\z)/i
  # Matches only a complete value, quoted or not, so the changed text is still valid YAML.
  LABELLED_SHA = /
    ^([ \t]*(?:-[ \t]+)?(?:uses|ref|control_plane_flow_ref):[ \t]+)(["']?)([^\s"'\#]*\b[0-9a-f]{40})\2
    [ \t]+\#[ \t]*(v[0-9a-z.-]+)(?:[ \t\r][^\n]*)?$
  /ix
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

  # Workflows with a pin whose release can't be read: a bare SHA, a branch, or a bad file.
  # Leaves out older ones, because replacing those fixes every pin in the file.
  def unknown
    versions.select { |_name, releases| releases.include?(nil) }.keys - older.keys
  end

  def commit_sha?
    pins.values.flatten.any? { |ref| ref.match?(FULL_COMMIT_SHA) }
  end

  private

  # A file is as old as its oldest readable pin.
  def known
    versions.transform_values { |releases| releases.compact.min }.compact
  end

  def versions
    @versions ||= pins.transform_values { |refs| refs.map { |ref| release(ref) } }
  end

  # Workflows without a cpflow pin belong to the app.
  def pins
    @pins ||= begin
      refs = Command::GenerateGithubActions.workflow_names.to_h { |name| [name, workflow_refs(name)] }
      refs.reject { |_name, workflow_refs| workflow_refs.empty? }
    end
  end

  def workflow_refs(name)
    path = @root_path.join(".github/workflows", name)
    return [] unless path.file?

    workflow = parse(path.read(encoding: "UTF-8").scrub)
    jobs = hashes(workflow.is_a?(Hash) ? workflow["jobs"] : nil)
    (jobs + jobs.flat_map { |job| hashes(job["steps"]) }).filter_map { |node| node_ref(node) }
  rescue Psych::Exception, SystemCallError
    [""]
  end

  # Falls back to the original text, so joining labels can never make a readable file unreadable.
  def parse(text)
    load_yaml(text.gsub(LABELLED_SHA, '\1\2\3#\4\2'))
  rescue Psych::SyntaxError
    load_yaml(text)
  end

  def load_yaml(text)
    YAML.safe_load(text, permitted_classes: [Date, Symbol, Time], aliases: true)
  end

  def hashes(collection)
    collection = collection.values if collection.is_a?(Hash)
    Array(collection).grep(Hash)
  end

  # The ref a job or step takes from cpflow, or nil when it takes none.
  def node_ref(node)
    inputs = node["with"].is_a?(Hash) ? node["with"] : {}
    case node["uses"]
    when %r{\Aactions/checkout@} then checkout_ref(inputs)
    when CPFLOW_ACTION then reusable_ref(inputs["control_plane_flow_ref"])
    else reusable_ref(node["uses"])
    end
  end

  # An empty ref can't be read, so its workflow is reported. Another type is never converted to
  # text: nested YAML aliases can expand a small file into gigabytes.
  def checkout_ref(inputs)
    return unless inputs["repository"] == REPOSITORY

    inputs["ref"].is_a?(String) ? inputs["ref"] : ""
  end

  def reusable_ref(value)
    return if value.nil?

    value.is_a?(String) ? value[REUSABLE_REF, 1] : ""
  end

  def release(ref)
    version = ref[FULL_COMMIT_SHA] ? ref.split("#", 2)[1] : ref
    version = version.to_s[RELEASE_TAG, 1]&.tr("-", ".")
    Gem::Version.new(version) if version && Gem::Version.correct?(version)
  end
end
