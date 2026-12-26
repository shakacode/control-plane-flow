# Secrets and ENV Values

You can store ENV values used by a container (within a workload) within Control Plane at the following levels:

1. Workload Container
2. GVC

For your "review apps," it is convenient to have simple ENVs stored in plain text in your source code. You will want to
keep some ENVs, like the Rails' `SECRET_KEY_BASE`, out of your source code. For staging and production apps, you will
set these values directly at the GVC or workload levels, so none of these ENV values are committed to the source code.

## Review app secrets

`cpflow setup-app` applies GVC, identity, secret, and secret policy templates and their supporting resources
before granting the app identity access to its secret and any configured shared secrets.
It starts applying workloads only after those steps succeed. This also repairs missing grants
on `--refresh-templates`. With `--skip-secrets-setup`, you manage access and template order yourself.

When a workload is unready, `cpflow-wait-for-health` summarizes common status messages.
Check Control Plane for details. The action omits the raw message because it may contain sensitive values.

For credentials and initialization scripts created by the PostgreSQL template, see
[PostgreSQL for disposable review apps](./postgres-review-apps.md).

For same-repository review apps that need only disposable credentials, opt in on
the dynamically matched review-app entry in `.controlplane/controlplane.yml`:

```yaml
apps:
  my-app-review:
    match_if_app_name_starts_with: true
    generated_review_secret_keys:
      - SECRET_KEY_BASE
      - RENDERER_PASSWORD
```

`cpflow setup-app` then creates a separate `APP_NAME-secrets` dictionary and
policy for each PR app, tags both resources with the exact app name, fills each
configured key with a random 256-bit hex value, and never prints the values.
`--refresh-templates` fills missing keys without rotating existing values.
Initial template application skips templates named for the generated dictionary
and policy, so templates cannot replace its values or broaden its access.
Refresh also skips the generated policy template.
Setup refuses to reuse a dictionary without the exact app tag or a policy that
targets another secret or binds another principal; it rechecks the policy
immediately before granting the app identity. Keep this
setting off persistent apps and do
not combine it with custom `secrets_name` or `secrets_policy_name`. Templates
that use `{{APP_SECRETS}}` automatically point at the PR-specific dictionary.
`cpflow delete` and delete-mode stale cleanup remove that dictionary and policy
before removing the app, provided the policy still targets the dictionary and
has no other bindings. Generated dictionaries carry an app marker; if a prior
attempt removed the policy first, cleanup can use that marker to remove only the
matching disposable dictionary. An unmarked policy is also left for inspection
if its dictionary is already gone. If the GVC was removed separately before disposable credential cleanup finished, rerun
`cpflow delete` with the same app name to finish secret cleanup. The generated
delete action calls that same recovery path when the GVC is already absent.
Cleanup still checks the app-specific names and tag if the key-generation option
was later removed. Unexpected grants or unmarked secrets leave those resources
for inspection.
This generates credentials only; external licenses, database accounts, and
provider tokens still require their own review-only provisioning.

Review apps run application code from pull requests. For repositories with external contributors, do not put sensitive
production or long-lived staging secrets in review apps. A secret reference such as `cpln://secret/...` protects the
value while it is stored in Control Plane configuration, but the value becomes readable by application code after it is
mounted into the review-app workload. Use generated dummy values, disposable databases, review-only renderer credentials,
and revocable service tokens for review apps.

For storing ENVs in the source code, we can use a level of indirection so that you can store an ENV value in your source
code like `cpln://secret/my-app-review-env-secrets.SECRET_KEY_BASE` and then have the secret value stored at the org
level, which applies to your GVCs mapped to that org.

Avoid pointing review-app templates at shared production secret dictionaries. If staging and review apps live in the same
Control Plane org, keep review-app secret dictionaries separate from persistent staging secrets, and restrict the Control
Plane identity bound to review workloads so it can reveal only the values those workloads need.

Review-app identity and policy templates in `.controlplane/templates/`, plus any `shared_secret_grants` in
`controlplane.yml`, are read from the PR branch at deploy time for same-repository PRs. `cpflow setup-app` applies
templates at first review-app creation, and `cpflow deploy-image` can bind configured shared-secret policies on later
redeploys. A PR can modify either path to bind the review workload's identity to any secret dictionary, including staging
ones. Each generated trigger path has its own fork guard; see
[Review app security for repositories with external contributors](./ci-automation.md#review-app-security-for-repositories-with-external-contributors)
for details. Removing any guard leaves one or more trigger paths unprotected.

For repositories with external contributors, treat the entire review-app identity and policy scope as untrusted and ensure
the staging token cannot reach sensitive resources even if the PR changes the template.

For setting up secrets, you'll need:

- **Org-level Secret:** This is where the values will be stored.
- **GVC Identity:** An identity that must be associated with each workload that requires access to the secret.
- **Org-level Policy:** A policy that binds the identity to the secret, granting the necessary permissions for the workload to access the secret.

You can do this during the initial app setup, like this:

1. Add the template for `app` to `.controlplane/templates`
2. Ensure that the `app` template is listed in `setup_app_templates` for the app in `.controlplane/controlplane.yml`
3. Run `cpflow setup-app -a $APP_NAME`
4. The secrets, secrets policy and identity will be automatically created, along with the proper binding
5. In the Control Plane console, upper left "Manage Org" menu, click on "Secrets"
6. Find the created secret (it will be in the `$APP_PREFIX-secrets` format) and add the secret env vars there
7. Use `cpln://secret/...` in the app to access the secret env vars (e.g., `cpln://secret/$APP_PREFIX-secrets.SOME_VAR`)

## Shared Secrets for Review Apps

Review apps often need access to a shared staging resource, such as one staging PostgreSQL workload or managed database.
Creating a database per pull request is expensive and slow, so you can create one shared org-level secret and policy,
then let each temporary review-app identity reveal that shared secret.

Create the shared dictionary secret and policy once in the staging org. The policy must target exactly the shared secret:

```yaml
kind: policy
name: my-app-review-database-secrets-policy
targetKind: secret
targetLinks:
  - //secret/my-app-review-database-secrets
```

Then declare the grant in the review app entry in `.controlplane/controlplane.yml`:

```yaml
apps:
  my-app-review:
    match_if_app_name_starts_with: true
    shared_secret_grants:
      - name: database
        secret_name: my-app-review-database-secrets
        policy_name: my-app-review-database-secrets-policy
```

Use the generated placeholder in templates instead of hardcoding the secret name:

```yaml
env:
  - name: DATABASE_URL
    value: cpln://secret/{{SHARED_SECRET_DATABASE}}.DATABASE_URL
```

`name` must be lower snake case. It becomes `{{SHARED_SECRET_<NAME>}}`, uppercased, in templates. `secret_name`
and `policy_name` must be Control Plane resource names: lowercase letters, numbers, and dashes only, starting and ending
with a letter or number.

`cpflow setup-app` still creates the per-app secret and policy for app-specific values, and also binds the app identity
to every configured shared policy. `cpflow deploy-image` repairs missing shared policy bindings before workloads are
updated, which helps existing review apps recover after the config is added. `cpflow delete` and `cpflow cleanup-stale-apps`
remove those shared policy bindings when a review app is deleted.

The generated Postgres template ships with `the_password` as a password placeholder. When a `shared_secret_grants`
target still has that exact value in its `password` field, `cpflow setup-app` and `cpflow deploy-image` warn before
release or deployment work because review apps will fail authentication until the value is replaced. The diagnostic
does not print secret values. It makes one bounded, non-retried reveal attempt with the current Control Plane token and
skips the check without blocking setup or deployment when that token cannot reveal the shared secret. Do not validate the replacement only by connecting to PostgreSQL through `127.0.0.1`:
a loopback `trust` rule in `pg_hba.conf` can allow that connection without checking the password and produce a false
pass. Verify the credential through a non-loopback path that uses the same authentication route as the review app.

For shared databases, keep runtime data isolated by using a per-review-app database name, schema, or tenant key. A common
pattern is to keep the host, user, and password in the shared secret, then have `hooks.post_creation` create the
PR-specific database/schema. Avoid a generic `hooks.pre_deletion` that drops the database: `cpflow delete` runs the
pre-deletion hook before it removes the app workloads, so live connections can make PostgreSQL reject the drop. Stop the
review app workloads first, or run cleanup from trusted admin automation against the shared Postgres workload. See
[Share One Control Plane Postgres for Staging and Review Apps](tips.md#share-one-control-plane-postgres-for-staging-and-review-apps)
for the full pattern.

Here are the manual steps for reference. We recommend that you follow the steps above:

1. In the upper left of the Control Plane console, "Manage Org" menu, click on "Secrets"
2. Create a secret with `Secret Type: Dictionary` (e.g., `my-secrets`) and add the secret env vars there
3. In the upper left "Manage GVC" menu, click on "Identities"
4. Create an identity (e.g., `my-identity`)
5. Navigate to the workload that you want to associate with the identity created
6. Click "Identity" on the left menu and select the identity created
7. In the lower left "Access Control" menu, click on "Policies"
8. Create a policy with `Target Kind: Secret` and add a binding with the `reveal` permission for the identity created
9. Use `cpln://secret/...` in the app to access the secret env vars (e.g., `cpln://secret/my-secrets.SOME_VAR`)
