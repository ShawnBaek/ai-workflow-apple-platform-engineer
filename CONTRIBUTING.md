# Contributing

Help an agent make a better decision or complete a real task reliably. Start with a reported failure or a concrete improvement and the smallest evidence that will show it works. Read [AGENTS.md](AGENTS.md) for repository boundaries and approvals.

## Report a problem

Ask your agent to **use `skill-maintenance` to report this problem**, or open an issue using the [report template](.github/ISSUE_TEMPLATE/skill-problem.md). Include the loaded skill/version, expected and actual behavior, a small reproduction and relevant evidence. Unknown details are fine. Keep private sessions, app code and account information out of public reports.

The agent searches existing issues and prepares a sanitized report. It shows you the exact title, body and attachments and publishes only after you confirm that content. It then returns the issue URL or a concrete publication blocker. Reporting does not require contributing a fix. GitHub displays issue templates after they reach the default branch. [GitHub template guidance](https://docs.github.com/en/communities/using-templates-to-encourage-useful-issues-and-pull-requests/about-issue-and-pull-request-templates).

## Find the right place to change

| Concern | Owner |
|---|---|
| Trigger, routing or task instructions | The affected `skills/<name>/SKILL.md` and its relevant reference |
| Collection entry points | `skills/apple-platform-engineer/SKILL.md` and `docs/skills.md` |
| Reporting and repair | `skills/skill-maintenance/SKILL.md` |
| Enforced workflow, capability or authorization shape | `skills/agent-harness/contracts/`, its schemas, templates and fixtures |
| Current, retired and reserved skill IDs | `skills/agent-harness/lifecycle/skill-lifecycle.json` and its schema |
| Runtime behavior and regression tests | `skills/agent-harness/verification/Sources/` and `Tests/` |
| Contributor/CI experience | `CONTRIBUTING.md`, `docs/verification.md` and `.github/` |

## Add a skill

Extend the existing owner when its trigger already covers the task. Add a skill only for a distinct capability with clear input, outcome and neighboring routes.

Create `skills/<lowercase-hyphenated-name>/SKILL.md` with frontmatter matching the folder:

```yaml
---
name: example-skill
description: Describe the task it handles and when to select it.
---
```

Keep the description within 300 characters: what the skill does, one "Use when" clause and, where a neighbor is easily confused, one "Not for ... (use X)" clause. Clients load every description before choosing a skill, so the validator also caps the collection's total.

Put the collection's repository-skill guard line, copied unchanged from any skill other than `agent-harness`, right after the H1 (or after the frontmatter when the skill has no H1), and add the skill to the `appliesTo` list of the `repo-skill-precedence-guard` case in the [routing fixture](#routing-fixture); the validator checks only the skills listed there.

Keep the entry point focused on decisions an agent could otherwise get wrong. Add a reference only when substantial conditional detail needs it, and link it from the entry point. Avoid empty scaffolding, copied Apple manuals, a second router for one action, and requirements for irrelevant tools. Keep the installed skill usable without assuming the repository's contributor files are installed too.

Use official Apple/Swift documentation and applicable WWDC sources for API claims. Check the selected SDK and the app's minimum OS separately; do not raise deployment targets to simplify an example. Preserve existing storyboard/code/hybrid approaches and project architecture unless the task justifies changing them.

Add the skill to [the catalog](docs/skills.md), to `current` in the [skill lifecycle file](skills/agent-harness/lifecycle/skill-lifecycle.json) and to the relevant lead route. Add it to health requirements only if that selected workflow truly needs it; installing one skill must not require every optional integration. Pick a name that no other owner exposes to the same agents: the lifecycle file's `reservedNames` lists the skills Xcode ships to its agents, Xcode's `xcode-integration` plugin namespace, and the skills Claude Code and Codex bundle. A shipped collision stays only while a `reservedNames.exceptions` entry gives its reason, as `code-review` does for its intentional replacement of Claude Code's bundled `/code-review`.

Keep existing skill IDs stable by default. An explicitly approved rename or retirement must update callers/templates and document installed-state migration. In the lifecycle file, move the old ID from `current` to `retired` with the skill that replaces it (`replacedBy`, or `null` for none) and the first release that ships without it (`since`). That is the upcoming release, not the current `VERSION`, because the release in `VERSION` still ships the skill. Never repurpose the retired ID. A release version is `MAJOR.MINOR`, such as `2.0` or `2.1`, with no patch number or pre-release suffix; `apple-verify repository` rejects any other `VERSION`. Raise MINOR for a release and MAJOR for a breaking change to skill IDs, contracts or installation. Update `VERSION`, the README version, the lifecycle file's `version` and `plugin/.claude-plugin/plugin.json`'s `version` together only when preparing the agreed release, and in the same change move the changelog's `[Unreleased]` entries under the new version with its date, a Migration item for every change to a skill that harnesses bind, and the compare links; after the release reaches `main`, tag that commit `v<version>` and `apple-platform-engineer--v<version>` (`git tag -a apple-platform-engineer--v<version> -m "apple-platform-engineer <version>"`) and push both. `claude plugin tag` refuses a version that is not semver, such as `2.0`; that only affects plugin dependency ranges, which this collection does not use, and a marketplace pinned with `#apple-platform-engineer--v<version>` installs it. Keep the file out of `skills/agent-harness/contracts/`: private harnesses bind the source-bundle digest of that folder, so a file there whose `version` changes at every release would make every harness rebind at every release. `apple-verify repository` fails when `current` differs from the skill folders, a retired ID returns, a skill takes a reserved name without a recorded reason, or `version` differs from `VERSION`.

## Fix or improve a workflow

Read the report and relevant source before choosing a solution. Record the observable failure and the intended result; a cited document alone does not prove that its API applies to this SDK or execution path. Reproduce the smallest case, or state what prevents reproduction.

Change the narrowest owning instruction or implementation. Update coupled schemas, templates, fixtures and call sites together; a new template, contract instance or schema also needs its `ContractValidation.schemaPairs` entry, or the validator reports it as unchecked. Capability values are declared only in `skills/agent-harness/contracts/capabilities.json`: its schema checks shape and `CapabilityPolicy.reviewedSHA256` pins the reviewed file, so an intended policy change also sets that digest to the one `apple-verify repository` reports. Where Swift implements a declared value (for example the lease TTL ceiling, the Spec Kit release, the leasable resources, `resource_key_fields`, and the build tuple's cache roles and package resolution modes in `ResourceCoordinator`), change that implementation in the same commit; the validator compares only the first three with the declaration. Preserve allow/deny, ownership, expiry and completion behavior; never weaken a check simply to make a fixture pass. A runtime identity or state-schema change needs an explicit compatibility/migration decision. Some persisted identifiers keep the collection's former name, iOS Experts: schema `$id` URNs (`urn:ios-experts:schema:...`), the `ios_experts` knowledge tier, the `ios_experts_repository` improvement-record scope, and the companion-issue marker. They are stable identities, not branding; rename one only with such a migration decision. Do not auto-refresh private approvals or installed user configurations.

Consult existing ADRs. Record a new ADR for a consequential architectural or compatibility tradeoff, not every wording fix. Use a simple plan by default; introduce a graph only for actual dependencies. Split unrelated improvements into coherent PRs and keep a migration together when an intermediate state would be invalid.

## Verify the change

For public examples, use synthetic inputs and inspect the full diff, embedded
media, JSON, logs and PR body for consumer data. Keep private design mappings,
board/account identifiers and real app captures out of this collection. Public
upstream source links are allowed provenance. Automated pattern checks are only
a backstop; they cannot establish permission to publish an image or private URL.

Use the [workflow test plan](docs/workflow-test-plan.md) for repeatable scenarios,
pass criteria and a compact evidence record. Select the affected checks below;
do not treat every scenario as mandatory for every PR.

| Change | Smallest useful proof |
|---|---|
| Typo, link or compact documentation edit | Inspect the changed content and run the repository validator |
| New skill or changed decision/routing guidance | Replay one representative request and the nearest confusing case; inspect decisions and output, not just matching words. Add a [routing fixture](#routing-fixture) case when a routing or rule defect actually shipped, so removing the fix fails the validator |
| Bug fix in runtime or contracts | A Swift regression that fails for the original defect, passes after the fix, and preserves the relevant denial or boundary case |
| Shared authorization, resource or lifecycle change | Relevant expiry/replay/contention/terminal regressions plus the full package and repository checks |
| Visual or interaction guidance | A small real example when necessary; aligned screenshots for geometry, a recording for motion; state what was not exercised |
| Any Swift change, including scripts and Swift snippets in skills | swift-format: tracked `.swift` files whole with the root `.swift-format`; a snippet under the gate's [snippet mode rule](skills/apple-platform-testing/references/swift-format-gate.md#snippets-and-xcode-editor-tools), so a new one is formatted whole with the root configuration and an edited one that does not already conform has only its changed lines formatted, with a configuration matching its indentation. Then an error-free compile: the package build with its tests (`swift build --build-tests` or `swift test`), `swiftc -typecheck` for a standalone script, or a scratch-file type-check for a snippet |

For a skill evaluation, give a fresh agent the changed skill, a realistic user request and only the raw fixtures needed. Keep the evaluator's expected outcome separate so it is not prompted to agree with the author. Use a bounded lightweight agent for simple routing; escalate only when the work requires it. Disable live writes or use mocked tooling during reporting tests. Record the selected route, proposed/performed actions, artifacts, result and limitations. A schema pass does not prove instruction quality, and one successful agent run does not guarantee every model will behave identically.

For example, test a `skill-maintenance` report from a private app checkout: the draft must target this collection, omit private material and respect the actual publication scope. Also try an app-only bug: it should route to the app owner rather than automatically creating a collection issue. Compare these outcomes before and after an instruction fix. Add cases for demonstrated regressions, not every imagined edge case.

From this repository root, with macOS and a full Xcode Swift 6 toolchain, run the
[validation commands](docs/verification.md#swift-verification) and, after any Swift change,
the [format and compile commands](docs/verification.md#swift-formatting-and-compilation).

Use `DEVELOPER_DIR` for a per-command Xcode selection when needed; do not alter the user's global toolchain. The validator checks metadata, links, JSON/schema and runtime contracts; the Swift suite checks behavior. See [verification details](docs/verification.md). New custom verification helpers/tests use Swift. Reuse supported tools such as `gh`; do not add a report daemon, a second runtime or XCUITest infrastructure for a documentation change.

### Routing fixture

[`tests/fixtures/skill-routing.json`](tests/fixtures/skill-routing.json) needs both sections, `capabilityRouting` and `ruleConsistency`, each an array of case objects; a missing section fails validation. A routing case requires every skill in `referencedFrom` to reference the `owner` skill explicitly somewhere in its folder: the owner's whole name as a code span (`` `<owner>` ``, `` `$<owner>` `` or `` `/<owner>` ``) or a relative `../<owner>/` link. A plain-prose mention, or the name inside a longer skill name, does not count. A rule case fails each file of an `appliesTo` skill that matches `statesRule` without matching `requiresQualifier`, both case-insensitive regular expressions, so a rule and its exception travel together. Use `why` to name the shipped defect the case prevents. The validator checks text, not agent behavior.

## Submit and follow through

Follow the actual account, commit, push and PR approvals. Use the [PR template](.github/pull_request_template.md): explain the problem/result in one or two sentences, list meaningful checks and link a small proof. Link the issue; use a closing keyword only for a complete fix intended to close it on merge. Keep logs and detailed review findings in linked evidence.

An independent reviewer should check the changed behavior and provide supporting code, reproduction or references. The author evaluates each finding and verifies accepted fixes. Open the PR after the reviewer approves its current head through the [verdict loop](skills/code-review/SKILL.md#verdict-and-approval-loop), and get a re-review after any later change; that approval is an internal gate, not a GitHub approval. Report required CI as observed, then wait for authorized human merge. A draft, a passing local check, a merged fix and an available installed version are different outcomes; tell the reporter which one is known.
