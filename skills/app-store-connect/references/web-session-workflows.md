# Web-session workflows (`asc web`)

Some App Store Connect and Developer Portal operations have no public API
endpoint. Examples: some bundle ID capabilities (App Attest, for one), app
creation, Sign in with Apple keys and APNs keys. When the App Store Connect API
rejects a request because the value or operation is not supported, check the
`asc web` family before you open a browser or ask the user to sign in.

These commands use undocumented web endpoints. They need the same account
guard and the same per-action approval as API calls. Commands, flags and output
fields below were checked against `asc` 7.14.0; read live `--help` again after
an upgrade.

## Reuse the cached session first

1. Run `asc web auth status --apple-id <GUARDED_APPLE_ACCOUNT>`. Without
   `--apple-id` it reports only the last cached session, which may belong to
   another account. When it reports `authenticated: true`, use that session.
   Do not open a browser sign-in page and do not ask the user to sign in again.
2. Pin every later web command to the guarded account and team: pass the same
   `--apple-id`, and `--developer-team <GUARDED_TEAM>` when the account belongs
   to more than one Developer Portal team. Stop if the team in the output does
   not match the private project guard.
3. When the session is not usable, read `autoSignIn` (and
   `autoSignInPausedUntil`) in the status output. If `autoSignIn` is true, the
   next web command signs in by itself with the stored credential; that is the
   same cached session and needs no new prompt. If it is false or paused, stop
   and ask the user to run `asc web auth login` themselves. A password or
   two-factor code goes to the CLI or the system's password manager, never into
   chat or command arguments.
4. After a 401/403 from a web command, check `auth status` once. Do not loop on
   logins or switch to another cached account.

A browser sign-in (developer.apple.com, appstoreconnect.apple.com) is the last
fallback, for an operation that neither the API nor `asc web` supports.

## Capabilities that the API cannot set

Web capability commands take the Developer Portal bundle ID resource ID (the
opaque `id`, not the reverse-DNS identifier) from `asc web bundle-ids list`.
For the apps checked so far it was the same value as the resource `id` from
`asc bundle-ids list`, but confirm it from the web list.

1. Find the capability ID in the team catalog:
   `asc web bundle-ids capabilities list --bundle-id <BUNDLE_RESOURCE_ID> --output json`.
   The catalog lists requestable entries, not what the App ID has.
2. Enable it, after the user approved this exact capability change:
   `asc web bundle-ids capabilities enable --bundle-id <BUNDLE_RESOURCE_ID> --capability <ID> --confirm`.
   Capabilities with required settings need `--settings-json` or
   `--associations-json`; opt-in capabilities must be requested in the
   Developer Portal first. `disable` and `sync-app-clip` are separate changes
   with their own approval.
3. Read the result back with `asc web bundle-ids view --bundle-id <BUNDLE_RESOURCE_ID>`.
   The API list (`asc bundle-ids capabilities list --bundle <BUNDLE_RESOURCE_ID>`)
   may be used as a second check, but it can omit capability types the public
   API does not support. The enable command's own verification can report a
   failure ("did not retain its requested state") even when the capability was
   saved (seen with `asc` 7.14.0). Read back before retrying, and never retry
   blindly.
4. Existing provisioning profiles do not pick up the new capability by
   themselves. Regenerate them, or let automatic signing refresh them on the
   next signed build, as a separate approved signing step.
