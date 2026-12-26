# frozen_string_literal: true

require "date"
require "yaml"

require_relative "staging_branch_validation"

module Command
  class UpdateGithubActions < Base # rubocop:disable Metrics/ClassLength
    include StagingBranchValidation

    NAME = "update-github-actions"
    OPTIONS = [staging_branch_option, {
      name: :workflows,
      params: {
        type: :array, banner: "FILE...",
        desc: "Explicitly add or replace these generated workflow filenames (default: preserve all workflows)"
      }
    }].freeze
    DESCRIPTION = "Regenerates GitHub Actions files for the installed cpflow version"
    LONG_DESCRIPTION = <<~DESC.freeze
      Refreshes helper files from the installed gem. Workflows load cpflow's
      composite actions from the pinned cpflow ref, so the command reports any
      `.github/actions/cpflow-*` copies left by cpflow 6.0.0 for you to delete
      once no workflow is pinned to 6.0.0. It never deletes them itself.
      All top-level workflows are preserved by default, including their refs,
      triggers, permissions, and deployment ownership. The command lists the
      workflows that pin an older cpflow release and prints the command that
      replaces them. Use --workflows FILE... to explicitly add or replace named
      generated workflows. Replacement resets
      each selected workflow to its template and matching v#{Cpflow::VERSION} ref;
      review and reapply any downstream customizations in the same PR.

      Selecting cpflow-deploy-staging.yml preserves a single existing push branch
      or the default main/master pair. Missing or ambiguous branches require
      --staging-branch BRANCH. This option requires selecting the staging workflow.

      A differing existing bin/test-cpflow-github-flow blocks all writes. Move
      downstream checks to executable bin/test-cpflow-github-flow-custom and
      remove or rename the old validator before updating. The generated validator
      invokes that extension after its baseline checks; the extension is never
      generated or overwritten. See docs/ci-automation.md for migration guidance.
    DESC
    EXAMPLES = <<~EX
      ```sh
      # Refresh helpers while preserving downstream workflows
      cpflow update-github-actions

      # When running cpflow through Bundler
      bundle exec cpflow update-github-actions

      # Explicitly replace the review-app wrapper
      cpflow update-github-actions --workflows cpflow-deploy-review-app.yml

      # Explicitly add or replace staging deployment from develop
      cpflow update-github-actions --workflows cpflow-deploy-staging.yml --staging-branch develop
      ```
    EX
    WITH_INFO_HEADER = false
    VALIDATIONS = [].freeze
    REQUIRES_STARTUP_CHECKS = false

    DEFAULT_STAGING_BRANCHES = %w[main master].freeze
    STAGING_WORKFLOW_PATH = Pathname.new(".github/workflows/cpflow-deploy-staging.yml")

    def call
      GenerateGithubActions.ensure_template_root!
      abort_if_no_generated_files!
      workflows = selected_workflows
      branch = selected_staging_branch(workflows)
      abort_if_custom_validator!
      regenerate(workflows, branch)
      report_vendored_actions

      print_post_update_message
      report_outdated_workflows
    end

    private

    def selected_workflows
      available = GenerateGithubActions.workflow_names
      selected = Array(config.options[:workflows])
      unknown = selected - available
      Shell.abort("Unknown --workflows: #{unknown.join(', ')}. Available: #{available.join(', ')}") if unknown.any?
      selected
    end

    def selected_staging_branch(workflows)
      branch = staging_branch
      return branch || inferred_staging_branch if workflows.include?(STAGING_WORKFLOW_PATH.basename.to_s)

      Shell.abort("--staging-branch requires --workflows cpflow-deploy-staging.yml") if branch
      nil
    end

    def abort_if_custom_validator!
      path = "bin/test-cpflow-github-flow"
      return unless File.exist?(path)
      return if File.binread(path) == File.binread(GenerateGithubActions.source_file(path))

      Shell.abort(<<~MESSAGE)
        #{path} differs from the current generated validator. No files were updated.
        Move downstream checks to executable bin/test-cpflow-github-flow-custom, then remove or rename
        #{path} and retry. See docs/ci-automation.md for the legacy validator migration.
      MESSAGE
    end

    def abort_if_no_generated_files!
      return if GenerateGithubActions.generated_files.any? { |path| File.exist?(path) }
      return if vendored_action_directories.any?

      Shell.abort(<<~MESSAGE)
        No generated cpflow GitHub Actions files found in this repository.
        Run `cpflow generate-github-actions` first to create the wrappers,
        then use `cpflow update-github-actions` after future gem upgrades.
      MESSAGE
    end

    # cpflow 6.0.0 copied its composite actions here. Scan the caller's tree rather than this
    # gem's action names, so a copy is still found after an action is renamed or removed.
    def vendored_action_directories
      Dir.glob(".github/actions/cpflow-*").select { |path| File.directory?(path) }.sort
    end

    # Whether a copy is still needed depends on the cpflow release each wrapper pins, which a
    # full-SHA pin does not reveal, so deletion stays a reviewed human step.
    def report_vendored_actions
      directories = vendored_action_directories
      return if directories.empty?

      Shell.warn(<<~MESSAGE)
        cpflow no longer generates or updates these local action copies:
        #{directories.map { |path| "- #{path}" }.join("\n")}
        A workflow pinned to cpflow 6.0.0 still runs them. Delete them once every cpflow workflow
        in this repository is pinned to a later release and none has a
        `uses: ./.github/actions/cpflow-*` line. See docs/ci-automation.md.
      MESSAGE
    end

    def regenerate(workflows, branch)
      previous_contents = workflow_contents(workflows)
      GithubActionsGenerator.new([branch].compact, workflows: workflows).invoke_all
      report_replaced_workflows(previous_contents)
    end

    def workflow_contents(names)
      names.to_h { |name| [name, ".github/workflows/#{name}"] }
           .select { |_name, path| File.file?(path) }
           .transform_values { |path| File.binread(path) }
    end

    # The gem ships only its current templates, so it cannot tell a downstream edit from a
    # template change. It names every file whose contents changed.
    def report_replaced_workflows(previous_contents)
      current_contents = workflow_contents(previous_contents.keys)
      replaced = previous_contents.keys.reject { |name| previous_contents[name] == current_contents[name] }
      return if replaced.empty?

      Shell.warn(<<~MESSAGE)
        Replaced these workflows in full, including any changes you had made to them:
        #{replaced.map { |name| "- #{name}" }.join("\n")}
        Review the diff and reapply the changes you still need.
      MESSAGE
    end

    def report_outdated_workflows
      pins = WorkflowPins.new
      report_unknown_workflows(pins.unknown)
      outdated = pins.older
      return if outdated.empty?

      Shell.warn(<<~MESSAGE)
        These workflows still run an older cpflow than the installed #{Cpflow::VERSION}:
        #{outdated.map { |name, version| "- #{name} (#{version})" }.join("\n")}

        #{replacement_steps(pins, outdated.keys).join("\n\n")}
      MESSAGE
    end

    def report_unknown_workflows(names)
      return if names.empty?

      Shell.warn("Could not tell which cpflow release these workflows pin, so check them by hand: #{names.join(', ')}.")
    end

    def replacement_steps(pins, names)
      staging = names & [STAGING_WORKFLOW_PATH.basename.to_s]
      staging = [] if staging.any? && staging_branch_inferable?(existing_staging_branches)

      steps = []
      steps << replacement_step(names - staging) if (names - staging).any?
      steps << staging_step(staging) if staging.any?
      steps << sha_pin_step if pins.commit_sha?
      steps
    end

    def replacement_step(names)
      "To update them, run this command, then review the diff and reapply your own changes:\n\n  " \
        "#{replacement_command(names)}"
    end

    def staging_step(names)
      "cpflow can't infer which branch deploys staging. Add that branch to the end of this command:\n\n  " \
        "#{replacement_command(names)} --staging-branch"
    end

    # An override from the shell or `.env` would pin its own release again, so the command
    # sets the variable itself. `.env` never replaces a variable that is already set.
    def replacement_command(names)
      override = "CPFLOW_GITHUB_ACTIONS_REF=v#{Cpflow::VERSION} " if ref_override?
      "#{override}cpflow update-github-actions --workflows #{names.join(' ')}"
    end

    def sha_pin_step
      "This pins the v#{Cpflow::VERSION} tag. To pin a commit SHA again, run " \
        "`bin/pin-cpflow-github-ref --version v#{Cpflow::VERSION} COMMIT_SHA`. " \
        "That repins every `cpflow-*.yml` workflow, including your own, so review the diff and run the " \
        "validator afterwards."
    end

    def ref_override?
      !["", "v#{Cpflow::VERSION}"].include?(ENV.fetch("CPFLOW_GITHUB_ACTIONS_REF", "").strip)
    end

    def print_post_update_message
      Shell.info("")
      Shell.info("Updated cpflow GitHub Actions files for cpflow #{Cpflow::VERSION}.")
      Shell.info("Preserved unselected workflows; review their refs and compatibility before committing.")
      Shell.info("Next: review the diff and run `bin/test-cpflow-github-flow`.")
      Shell.info("If you run cpflow through Bundler, start each `cpflow` command with `bundle exec` " \
                 "and use `bin/test-cpflow-github-flow bundle exec cpflow`.")
    end

    def inferred_staging_branch
      branches = existing_staging_branches
      unless staging_branch_inferable?(branches)
        Shell.abort("Cannot infer staging deployment branch. Pass --staging-branch BRANCH to explicitly set it.")
      end

      branches.first unless default_staging_branches?(branches)
    end

    def staging_branch_inferable?(branches)
      default_staging_branches?(branches) || (branches.length == 1 && valid_staging_branch?(branches.first))
    end

    def default_staging_branches?(branches)
      branches.sort == DEFAULT_STAGING_BRANCHES.sort
    end

    def existing_staging_branches
      push = parsed_staging_workflow_on["push"]
      branches = push.is_a?(Hash) ? push["branches"] : nil
      branches.is_a?(Array) && branches.all?(String) ? branches : []
    end

    def parsed_staging_workflow_on
      return {} unless STAGING_WORKFLOW_PATH.file?

      workflow = YAML.load_file(STAGING_WORKFLOW_PATH, permitted_classes: [Date, Symbol, Time], aliases: true)
      workflow_on = workflow.is_a?(Hash) ? workflow["on"] || workflow[true] : nil
      workflow_on.is_a?(Hash) ? workflow_on : {}
    rescue Psych::SyntaxError => e
      Shell.abort(
        "Could not parse #{STAGING_WORKFLOW_PATH}: #{e.message}. " \
        "Pass --staging-branch BRANCH to explicitly replace its staging deployment branch."
      )
    end
  end
end
