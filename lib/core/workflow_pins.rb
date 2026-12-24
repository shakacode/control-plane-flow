# frozen_string_literal: true

# Compares the cpflow release each generated workflow pins with the installed gem.
#
# Downstream repos often pin a commit SHA and name its release in a trailing comment
# (`@<sha> # v6.2.0`, as `bin/pin-cpflow-github-ref` writes it). A YAML parser drops that
# comment, so this reads the raw text.
class WorkflowPins
  REF = /["']?(?<ref>[^\s"'#]+)["']?(?:[ \t]+#[ \t]*(?<label>\S+))?/
  # Match only the keys that select what runs, so a ref mentioned in a comment doesn't count.
  PATTERNS = [
    %r{^[ \t]*(?:-[ \t]+)?(?:uses|control_plane_flow_ref):[ \t]+["']?shakacode/control-plane-flow/[^\s@]+@#{REF}},
    %r{^[ \t]*repository:[ \t]+["']?shakacode/control-plane-flow\b[^\n]*\n[ \t]+ref:[ \t]+#{REF}}
  ].freeze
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

  # Workflows that pin cpflow without naming a release, such as a bare SHA or a branch.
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

  def pins(name)
    text = workflow_path(name).read(encoding: "UTF-8").scrub
    PATTERNS.flat_map { |pattern| text.scan(pattern) }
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
