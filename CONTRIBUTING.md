# Contributing

## Before Opening a Pull Request

Please start with an open issue labeled `good first issue` or `help wanted`, or discuss the proposed change in an issue before investing significant work. Pull requests should link the accepted issue and explain the user problem or regression they address.

Small typo fixes are welcome without prior discussion. Unsolicited coverage-only changes, refactors, formatting or generated-file churn, dependency or workflow changes, and broad documentation rewrites may be closed when they do not address an accepted issue, a demonstrated regression, or a maintainer request.

Keep each pull request focused, include the relevant validation, and update tests, documentation, and `CHANGELOG.md` when the change affects them. Contributors remain responsible for reviewing and understanding everything they submit, including AI-assisted content and automated review suggestions.

## Installation

Rather than installing `cpflow` as a Ruby gem, install this repo locally and alias the `cpflow` command globally for easier
access, e.g.:

```sh
git clone https://github.com/shakacode/control-plane-flow

# Create an alias in some local shell startup script, e.g., `.profile`, `.bashrc`, etc.
alias cpflow="~/projects/control-plane-flow/bin/cpflow"
```

## Linting

Before committing or pushing code, be sure to:

- Run `bundle exec rake update_command_docs` to sync any doc changes made in the source code to the docs
- Run `bundle exec rubocop -a` to fix any linting errors

You can also install [overcommit](https://github.com/sds/overcommit) and let it automatically check for you:

```sh
gem install overcommit

overcommit --install
```

## GitHub Actions Dependencies

Every repository-based external `uses:` entry under `.github/workflows/` or `.github/actions/` must use an immutable,
lowercase 40-character commit SHA followed by the exact release tag in a same-line comment. Do not use moving
major-version tags or branch names. New action repositories also require explicit review before they are added to
`trusted_actions` in `.agents/trusted-actions.yml`. Docker actions must use an exact `sha256:` image digest; manually
review the registry, image, and digest because Docker references are outside the repository allowlist.
Generated downstream calls to Control Plane Flow's cross-repository reusable workflows are the deliberate exception:
they use an exact `vX.Y.Z` release tag so the workflow source stays aligned with the released `cpflow` gem.

Dependabot proposes one grouped weekly version-update pull request across both configured GitHub Actions directories.
GitHub does not create Dependabot alerts for SHA-pinned actions, so security-only grouping cannot propose fixes for
these references. Grouped version updates keep these pins current without opening a separate pull request per action.
See [GitHub’s action vulnerability monitoring limitations](https://docs.github.com/en/actions/reference/security/secure-use#monitoring-the-actions-in-your-workflows).
For each pin update, verify that the release tag resolves to the proposed commit, review the upstream release and diff,
and keep the version comment synchronized with the pin.
Dependabot-authored and fork pull requests receive no repository secrets, so `RSpec (Fast)` skips
`Setup Control Plane tools`, records that omission in the GitHub step summary, and runs the credential-free offline
unit suite instead of failing on unauthenticated `cpln` login. Because those runs omit live Control Plane specs and
the 84% full-suite coverage floor, a maintainer must run the full credentialed suite before merging (for example via
a superseding maintainer pull request). Both `RSpec (Fast)` and the `Ruby 3.3 compatibility` and
`Ruby 3.4 compatibility` jobs run `spec/github_actions_dependency_policy_spec.rb`, so a bump that leaves
`.github/actions/**`, the generated templates, or the `EXPECTED_CPFLOW_CHECKOUT_ACTION` constant behind still fails
there. A Dependabot bump that omits any of the four pin sites is therefore never merged directly: a maintainer opens
a pull request that supersedes it and lands the same pin. That maintainer pull request must update the pin in all
four places, or CI fails:

- `.github/workflows/**` and `.github/actions/**` — the workflows that actually run in this repository.
- `lib/github_flow_templates/.github/workflows/**` — the workflows generated into downstream repositories.
- `lib/github_flow_templates/bin/test-cpflow-github-flow` — the `EXPECTED_CPFLOW_CHECKOUT_ACTION` constant.
- `spec/command/generate_github_actions_spec.rb` and `spec/github_workflows_spec.rb` — the assertions that hard-code
  the expected SHA.

`spec/github_actions_dependency_policy_spec.rb` guards the first three. It fails when a template occurrence's commit
SHA or version comment drifts from the repository pin for the same action, when a template `uses:` entry is left on a
mutable ref such as `@v7` or `@main`, or when a template pins an external action that the repository workflows do not
use. Only script constants such as `EXPECTED_CPFLOW_CHECKOUT_ACTION` and `docker://` image references may omit the
version comment, because neither is a workflow step with somewhere to hang a same-line release tag. Calls to cpflow's
own reusable workflows under `.github/workflows/` are the one exception to the commit-pin rule, and only for the
`@__CPFLOW_GITHUB_ACTIONS_REF__` generator placeholder or an exact release tag. `@main` and `@v5` fail, and so does any
other `shakacode/control-plane-flow` reference, such as `shakacode/control-plane-flow/some-action@v6.0.0` or the bare
repository, which must be commit-pinned like any external action. The literal `vX.Y.Z` is accepted only in the verifier
script's `EXPECTED_PROMOTE_WORKFLOW_REF_FORMAT` constant, never in a workflow step.

## Docs Site Dispatch

The `trigger-docs-site.yml` workflow notifies `shakacode/controlplaneflow-com` when docs-related files change on `main`.
It requires these repository secrets:

- `DOCS_DISPATCH_APP_ID`: the GitHub App ID used to create the dispatch token
- `DOCS_DISPATCH_APP_KEY`: the GitHub App private key PEM for that app

GitHub's REST docs for the repository dispatch endpoint list **Contents: Write** as the required repository permission for
GitHub App installation tokens. This is separate from **Actions: Write**, which is used by other workflow APIs. Install
the app on `shakacode/controlplaneflow-com` with **Contents: Write**. If the dispatch succeeds but the docs site does not
rebuild, check the target repo's workflow runs for the matching `docs-updated` event.

Manual runs should be started from `main`; non-main manual dispatches are skipped before token generation or docs-site
notification. The GitHub Actions run can therefore finish without dispatching anything when a non-main ref is selected.
The workflow deduplicates runs by workflow and ref with `cancel-in-progress: true`, so consecutive `main` runs can
supersede one another; that is expected because the newest docs state wins.

If the job fails and the summary shows `Dispatch outcome: skipped`, the dispatch step did not run because an earlier step
failed. Check the `Generate GitHub App token` step first, including the App ID, private key secret, installation, and target
repository permissions.

If a manual dispatch is canceled and no later successful `main` run replaces it, re-trigger the manual run from `main`. If
the run is canceled while the dispatch step is already executing, the target repo may already have received the event; check
the target repo workflow runs before re-triggering. Duplicate dispatches are harmless, but they can rebuild the docs site
twice.

## Testing

See [the spec README](./spec/README.md) for credential-free local examples and the distinction between offline and Control Plane-backed specs.

Specs that use real apps need full access to a Control Plane org. Set it as the `CPLN_ORG` environment variable when running the full suite (or in the `.env` file):

```sh
CPLN_ORG=your-org-for-tests bundle exec rspec
```

Alternatively, you might have a `.envrc` file with:

```sh
export CPLN_ORG=shakacode-heroku-to-control-plane-ci
export RSPEC_RETRY_RETRY_COUNT=1
```

Tests are separated between fast and slow. Slow tests can take a long time and usually involve building / deploying images and waiting for workloads to be ready / not ready. GitHub Actions runs the slow suite on Mondays at 02:00 UTC, and you can still start it manually with `workflow_dispatch`. Both paths use the same shared-org queue, so overlapping live-org runs remain serialized.

When a scheduled slow-suite run fails, GitHub Actions creates or updates one `Scheduled slow suite failing` issue with a link to the latest failed run. Resolve that issue after a scheduled slow-suite run succeeds.

If you add a slow test, tag it with `slow`. Tests without a `slow` tag are considered fast by default.

To run fast tests:

```sh
CPLN_ORG=your-org-for-tests bundle exec rspec --tag ~slow
```

To run slow tests:

```sh
CPLN_ORG=your-org-for-tests bundle exec rspec --tag slow
```

## Debugging

1. Use the `--verbose` option to see more detailed logs.
2. Use the `--trace` option to see full logging of HTTP requests. Warning, this will display keys to your logs or console.
1. Add a breakpoint (`debugger`) to any line of code you want to debug.
2. Modify the `lib/command/test.rb` file to trigger the code you want to test. To simulate a command, you can use
   `run_cpflow_command` (e.g., `run_cpflow_command("deploy-image", "-a", "my-app-name")` would be the same as running
   `cpflow deploy-image -a my-app-name`).
3. Run the `test` command in your test app with a `.controlplane` directory.

```sh
cpflow test
```

## Developing the GitHub flow generator

`cpflow generate-github-actions` copies workflow templates in `lib/github_flow_templates/` into a target repo's `.github/` directory. The composite actions those workflows call stay in this repository's `.github/actions/cpflow-*`; workflows load them from the pinned `.cpflow` checkout as `./.cpflow/.github/actions/cpflow-*`. To work on this feature:

- **Edit each canonical source in place.** The generator does no string-mangling beyond a small set of substitutions handled in `lib/command/generate_github_actions.rb`; what you put in `lib/github_flow_templates/.github/` is (almost) exactly what ships into a generated repo. Edit composite actions in the root `.github/actions/cpflow-*` directories; they are not copied downstream. Make changes in those canonical sources, not in a generated copy.
- **Surface area to keep consistent.** A change to a PR command (e.g. `+review-app-deploy`) usually touches three places: the trigger workflow (`lib/github_flow_templates/.github/workflows/cpflow-deploy-review-app.yml`), the PR-open quick reference (`cpflow-review-app-help.yml`), and the long-form help (`lib/github_flow_templates/.github/cpflow-help.md`). The AI flow prompt (`lib/command/ai_github_flow_prompt.txt`, mirrored in `docs/ai-github-flow-prompt.md`) also names commands and should be kept in sync.
- **Run the generator spec on every change:**

  ```sh
  bundle exec rspec spec/command/generate_github_actions_spec.rb
  ```

  It generates the templates into a tmp playground and asserts on their contents — most regressions in the templates will fail there.
- **Lint the templates.** Generated workflows are checked with `actionlint` in CI. Install it locally and run `actionlint lib/github_flow_templates/.github/workflows/*.yml` to catch issues before pushing.
- **Advanced: testing changes to generated workflows.** Comment-triggered runs (`+review-app-deploy`, `+review-app-delete`, `+review-app-help`) execute the workflow code from the repository's default branch, so they will not exercise your PR-branch changes. Generate the workflows into a downstream test repo, push to a feature branch, then dispatch each affected workflow with `gh`:

  ```sh
  gh workflow run cpflow-deploy-review-app.yml --ref <your-pr-branch> -f pr_number=<pr-number>
  gh workflow run cpflow-delete-review-app.yml --ref <your-pr-branch> -f pr_number=<pr-number>
  gh workflow run cpflow-help-command.yml      --ref <your-pr-branch> -f pr_number=<pr-number>
  ```

## Releasing

See [Releasing the Gem](./docs/releasing.md) for the changelog-first Ruby gem release process. In short: run
`/update-changelog release`, merge the generated changelog PR, then run `bundle exec rake release`. This project
releases only the `cpflow` RubyGem; there is no npm publishing step.
