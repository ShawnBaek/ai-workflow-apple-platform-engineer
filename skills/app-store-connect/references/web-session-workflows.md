# Web-session workflows (`asc web`)

Some App Store Connect and Developer Portal operations have no public API
endpoint. Examples: some bundle ID capabilities (App Attest, for one), app
creation, Sign in with Apple keys and APNs keys. When the App Store Connect API
rejects a request because the value or operation is not supported, check the
`asc web` family before you open a browser or ask the user to sign in.

These commands use undocumented web endpoints. They need the same account
guard and the same per-action approval as API calls. Treat a CLI version change
as a reason to read live `--help` again.

## Reuse the cached session first

1. Run `asc web auth status` (structured output). If it reports
   `authenticated: true` and the developer team matches the private project
   guard, use the session as it is. Do not open a browser sign-in page and do
   not ask the user to sign in again.
2. Only when the status is unauthenticated, expired, or the team does not match,
   stop and ask the user to run `asc web auth login` themselves. The login may
   ask for a password and a two-factor code: those go to the CLI or the
   system's password manager, never into chat or command arguments.
3. After a 401/403 from a web command, check `asc web auth status` once. Do not
   loop on logins or switch to another cached account.

A browser sign-in (developer.apple.com, appstoreconnect.apple.com) is the last
fallback, for an operation that neither the API nor `asc web` supports.

## Capabilities that the API cannot set

1. Find the capability ID in the team catalog:
   `asc web bundle-ids capabilities list --bundle-id <BUNDLE_RESOURCE_ID> --output json`
   (search the JSON for the capability name; the catalog lists requestable
   entries, not what the App ID has).
2. Enable it, after the user approved this exact capability change:
   `asc web bundle-ids capabilities enable --bundle-id <BUNDLE_RESOURCE_ID> --capability <ID> --confirm`
3. Read the result back from an independent source:
   `asc bundle-ids capabilities list --bundle <BUNDLE_RESOURCE_ID> --output json`
   or `asc web bundle-ids view --bundle-id <BUNDLE_RESOURCE_ID>`.
   The enable command's own verification can report a failure ("did not retain
   its requested state") even when the capability was saved. Read back before
   retrying, and never retry blindly.
4. Existing provisioning profiles do not pick up the new capability by
   themselves. Regenerate them, or let automatic signing refresh them on the
   next signed build, as a separate approved signing step.
