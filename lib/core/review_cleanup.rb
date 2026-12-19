# frozen_string_literal: true

require "securerandom"
require "tmpdir"

# Reuse the same mutex, receipt format and API as the deploy runners.
class ReviewCleanup
  class Failure < RuntimeError; end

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
      yield self
      # Do not unlock on failure. An interrupted write may still be in flight.
      run("deployment_lock", "release")
    end
  end

  def stop(workloads)
    run("review_workloads", "stop", "--policy", JSON.generate(images: workloads.to_h { |name| [name, name] }))
  end

  private

  def run(script, operation, *extra)
    return if system("python3", "-B", File.join(SCRIPTS, "#{script}.py"), operation, *@args, *extra)

    raise Failure, "Review cleanup failed for #{@app}. Inspect the deployment lock before retrying."
  end
end
