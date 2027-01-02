# frozen_string_literal: true

require "English"
require "securerandom"
require "tmpdir"

# Reuse the same mutex, receipt format and API as the deploy runners.
class ReviewCleanup
  class Failure < RuntimeError; end
  class NotStarted < Failure; end
  private_constant :NotStarted

  # review_workloads.py exits with this status when a stop fails before its first write.
  NOTHING_WRITTEN = 3
  SCRIPTS = File.expand_path("../../.github/scripts", __dir__)

  def initialize(controlplane, app)
    @org = controlplane.org
    @app = app
  end

  def with_lock
    Dir.mktmpdir("cpflow-cleanup") do |dir|
      run = ENV.values_at("GITHUB_REPOSITORY", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT")
      owner = ["cleanup", *run, SecureRandom.uuid].compact.join(":")
      puts "Review cleanup for #{@app} using lock owner #{owner}"
      @args = ["--org", @org, "--app", @app, "--owner", owner,
               "--receipt", File.join(dir, "lock.json")]
      run("deployment_lock", "acquire")
      inspect_and_stop { yield self }
      run("deployment_lock", "release")
    end
  end

  def stop(workloads)
    policy = JSON.generate(images: workloads.to_h { |name| [name, name] })
    @stop_started = true
    run("review_workloads", "stop", "--policy", policy)
  rescue Failure, SystemCallError => e
    raise unless stop_wrote_nothing?(e)

    @stop_started = false
    raise Failure, "Review cleanup changed nothing for #{@app}. Fix the reported problem before retrying."
  end

  private

  def stop_wrote_nothing?(error)
    error.is_a?(NotStarted) || error.is_a?(SystemCallError) || $CHILD_STATUS&.exitstatus == NOTHING_WRITTEN
  end

  def inspect_and_stop
    @stop_started = false
    yield
  rescue StandardError
    # Only a stop that may have written can leave remote work running.
    run("deployment_lock", "release") unless @stop_started
    raise
  end

  def run(script, operation, *extra)
    result = system("python3", "-B", File.join(SCRIPTS, "#{script}.py"), operation, *@args, *extra)
    return if result

    error_class = result.nil? ? NotStarted : Failure
    raise error_class, "Review cleanup failed for #{@app}. Inspect the deployment lock before retrying."
  end
end
