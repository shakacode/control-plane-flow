# frozen_string_literal: true

require "yaml"

# Compares the cpflow release each generated workflow pins with the installed gem.
#
# Downstream repos often pin a commit SHA and name its release in a trailing comment
# (`@<sha> # v6.2.0`, as `bin/pin-cpflow-github-ref` writes it). Loading YAML drops that
# comment, so the pins come from the YAML and the SHA labels from the text.
class WorkflowPins
  REPOSITORY = "shakacode/control-plane-flow"
  REUSABLE_REF = %r{\A#{REPOSITORY}/[^@]+@(.+)\z}
  FULL_COMMIT_SHA = /\A[0-9a-f]{40}\z/i
  LABELLED_SHA = /
    ^[ \t]*(?:-[ \t]+)?(?:uses|ref):[^\n\#]*
    \b([0-9a-f]{40})["']?[ \t]+\#[ \t]*(\S+)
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

  # Workflows whose release can't be read: a bare SHA, a branch, or a file that isn't valid YAML.
  def unknown
    versions.select { |_name, version| version.nil? }.keys
  end

  def commit_sha?(name)
    pins(name).any? { |ref| ref.match?(FULL_COMMIT_SHA) }
  end

  private

  def known
    versions.compact
  end

  # A file is as old as its oldest pin. Workflows without a cpflow pin belong to the app.
  def versions
    @versions ||= workflow_names.reject { |name| pins(name).empty? }.to_h do |name|
      labels = sha_labels(name)
      [name, pins(name).filter_map { |ref| release(labels.fetch(ref, ref)) }.min]
    end
  end

  # A SHA has one release, so one with conflicting labels has no known release.
  def sha_labels(name)
    pairs = text(name).scan(LABELLED_SHA).uniq
    pairs.to_h.select { |sha, _label| pairs.map(&:first).one?(sha) }
  end

  def workflow_names
    Command::GenerateGithubActions.workflow_names.select { |name| workflow_path(name).file? }
  end

  # Reads only the refs that select what runs: a job's or step's `uses`, and the checkout of
  # cpflow's source.
  def pins(name)
    workflow = YAML.safe_load(text(name), aliases: true)
    jobs = hashes(workflow.is_a?(Hash) ? workflow["jobs"] : nil)
    (jobs + jobs.flat_map { |job| hashes(job["steps"]) }).flat_map { |node| node_pins(node) }
  rescue Psych::Exception
    [""]
  end

  def hashes(collection)
    collection = collection.values if collection.is_a?(Hash)
    Array(collection).grep(Hash)
  end

  def node_pins(node)
    inputs = node["with"].is_a?(Hash) ? node["with"] : {}
    uses = node["uses"].to_s
    return [inputs["ref"].to_s] if uses.start_with?("actions/checkout@") && inputs["repository"] == REPOSITORY

    [uses[REUSABLE_REF, 1]].compact
  end

  def text(name)
    workflow_path(name).read(encoding: "UTF-8").scrub
  end

  def workflow_path(name)
    @root_path.join(".github/workflows", name)
  end

  def release(ref)
    version = ref[RELEASE_TAG, 1]&.tr("-", ".")
    Gem::Version.new(version) if version && Gem::Version.correct?(version)
  end
end
