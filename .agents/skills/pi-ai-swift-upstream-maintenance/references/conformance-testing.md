# Conformance testing

Use this reference to verify the Swift semantic translation against a fixed
upstream revision. Repository sync and defect repair still follow the repo
prompt. This reference defines the acceptance evidence and how to interpret it.

## Scope and oracle

Declare the target revision and behavioral scope before selecting tests. Read
the exact upstream tests, fixtures, and relevant source from that revision.
Preserve the upstream tests' inputs, assertions, parameterized cases, and skip
conditions. Upstream source is the oracle when existing tests omit a behavior.

Apply the repository ownership filter to the complete upstream test inventory:
provider capabilities, authentication, request projection, response/event
normalization, usage, cancellation, and provider failure semantics belong here.
Caller transcript assembly, agent loops, and product behavior retain their
existing owners. A test's TypeScript location alone establishes neither Swift
ownership nor inapplicability. SDK-implemented observable authentication or
retry behavior may still be provider-owned; inspect the contract before
excluding it. Do not port caller/session types to make a test runnable.

Classify every discovered suite as adopted, not yet adopted, or outside the
declared ownership scope with a source-based reason. Expand parameterized tests
when accounting for executed cases. Preserve duplicate case occurrences.
Keep suites, cases, and native invocation counts separate. Avoid hard-coded
historical totals or a denominator containing only convenient passing tests.

## Execute upstream tests against Swift

Prefer the existing `Scripts/Conformance` harness. It runs the same unchanged
upstream test files twice: once against TypeScript, then against Swift through
the bridge. Keep the upstream test/source checkout clean. The bridge may adapt
language representations and inject mocked transports; it must not replace
assertions or reproduce the Swift-owned algorithm in JavaScript.

For each adopted case, establish all of the following:

- The original reference case passed, and the same original assertions passed
  with Swift. Match by source test identity and parameterized occurrence.
- Invocation evidence associates that case with the corresponding native
  operation. Match each protocol’s dispatch count per case. Each native
  stream ID must pair one encode with one subsequent decode on the same
  protocol, including failure and cancellation. A synchronous missing-credential
  rejection uses a separate preflight record. Inspect `streamEvidenceGaps`
  for missing, duplicate or crossed records. Helper calls cannot establish
  protocol dispatch.
- The bridge preserves the input and all asserted behavior across its seam.
  Representability failures remain interface gaps rather than fabricated
  defaults, dropped fields, or successful empty results.

Review what remains TypeScript infrastructure: transcript preparation, SDK
transport, fixture credentials, callbacks, or measurement. Assertions satisfied
entirely by that infrastructure do not prove the corresponding Swift behavior.
For example, a JavaScript heap measurement cannot establish native memory
release. Record these boundaries alongside the result.

Where an upstream case cannot run directly, derive a differential fixture from
the exact upstream implementation. Preserve its input, expected observable
result, source revision/path/test identity, and hashes in the existing evidence
mechanism. Run that fixture against Swift with equivalent assertions. Report
this as source-derived differential coverage; do not count a rewritten test as
an unchanged upstream suite. Never generate expected results from Swift or
hand-write a success result when the upstream oracle can execute.

## Compare the behavior under test

Compare both accepted and rejected inputs. Check request URL, headers, body,
defaults and omission rules; event order and block lifecycle; partial tool
arguments, reasoning/signatures, replay, terminal state, usage, and failure
semantics where the case exercises them. Final assistant text alone cannot
establish these invariants.

Capture oracle events at emission time with independent snapshots. A mutable
partial message inspected after completion can hide an incorrect earlier
event. Preserve ordering, JSON types, missing versus null values, and opaque
provider data where observable. Normalize only demonstrated nondeterministic
differences, documenting what is removed and why it cannot hide the invariant.

When adding a case or repairing a discrepancy, prove that the original Swift
behavior fails the relevant assertion, or use a targeted mutation that violates
that invariant. A passing bridge invocation without a discriminating assertion
is insufficient. Keep native-only concurrency/resource tests and actual-runtime
consumer tests as complementary evidence; neither replaces upstream cases.

## Existing runner and result interpretation

Inspect these executable authorities before changing adoption or reporting:

- `Scripts/Conformance/suites.json`: reviewed adopted suites and exclusions.
- `Scripts/Conformance/run.py`: revision check, two implementations, dispatch
  evidence, case classification, and report aggregation.
- `Scripts/Conformance/vitest.config.mjs`, `bridge.mjs`, and `SwiftProbe.swift`:
  test routing, adaptations, and actual native execution.
- `Scripts/tests/test_conformance_reporting.py`: guards against false passes
  from TypeScript-only execution, missing cases, wrong dispatch, and gaps.
- `Fixtures/Manifest.json` and `Fixtures/Differential/Coverage.json`:
  source-derived fixture provenance and supplementary differential coverage.

After preparing the exact accepted upstream and its dependencies, run from the
Swift repository:

```sh
python3 Scripts/Conformance/run.py
```

The default upstream is `.build/upstreams/pi`; the default result is
`.build/conformance/report.json`. Use `--help` to confirm installed options.
`--upstream` selects a prepared checkout, `--output` selects the result directory,
and repeatable `--test` selects suites already listed in the reviewed manifest.
Without `--candidate`, the checkout must match `Upstream.lock.json`.

`--offline` selects the separate full-manifest offline criterion.
`--build-root` moves SwiftPM build, cache, configuration and security state to
the specified directory and disables SwiftPM Keychain/netrc authentication.
Without it, the ordinary harness retains its existing build locations. The
workflow and CLI help are authoritative for installed options and tool versions.

Use focused suites to diagnose a discrepancy and run the full reviewed
manifest when claiming that manifest passes. Serialize runs sharing the
checkout/build scratch path. Retain the machine-readable reports and invocation
evidence. Rerun affected reporting tests when the harness changes, and perform
the repository's required native/platform gates when implementation changes.
A skill-only edit requires skill validation, not a provider/App test run.

## Reviewed candidates

Use the full Git SHA. `Scripts/Conformance/candidate.py` requires one
`candidate-v*.json` profile matching both the accepted base and the requested
candidate, with current suite and scope audit hashes. Review new, removed
and excluded suites against the exact source. A current branch head may
lack a matching published model archive. Report that gap without borrowing
another release's catalog or moving the accepted lock.

Run the isolated candidate comparison with a fresh output directory.

```sh
python3 -B Scripts/Conformance/ci.py --candidate "$candidate" --output "$evidence"
```

For a prepared clean checkout with dependencies, built schema and the verified
published catalog, use the same target in the focused or full runner.

```sh
python3 -B Scripts/Conformance/run.py --candidate "$candidate" --upstream "$checkout" --offline --output "$evidence"
```

The candidate path builds an isolated Swift package with that release's
catalog. Candidate CI runs the conformance tooling tests and the full
comparison. It omits the accepted signal, historical fixture suite, Swift
formatting and native unit suite. A candidate pass alone cannot promote a pin.

For authorized sync staging, bind `baseMappingSHA256` to the accepted
`UpstreamMappings/pi-ai.json` bytes. Put version-specific `update` (`set` or
`append`), `remove` and `add` operations in `mappingChanges`. Use an empty
object for unchanged mappings. Review dependency references on rename and
record deleted paths in `removeSourcePaths`. Run
`Scripts/stage-upstream-candidate.py` with `--candidate`, `--upstream` and
a new `--output`. Verify the staged fixtures and run the full acceptance
gates before promoting. Rerun the accepted checks after promotion.

## Result interpretation

Interpret the current per-case `conformanceStatus` without collapsing failures:

| Status | Interpretation |
| --- | --- |
| `passed` | Reference and Swift assertions passed with required native operation and dispatch evidence. |
| `not_executed` | A reference or Swift case was skipped/pending; inspect its actual skip condition. |
| `upstream_failure` | The reference did not pass, so the comparison has no passing baseline. |
| `bridge_gap` | Required native execution/operation evidence is missing. |
| `interface_gap` | The bridge/request seam cannot represent a required capability. |
| `collection_mismatch` | The two runs collected different case occurrences. |
| `scope_audit_conflict` | Provider evidence conflicts with an audited exclusion. |
| `dispatch_mismatch` | The selected Swift wire protocol differs from the reference dispatch. |
| `mismatch` | The reference passed and Swift assertions failed; investigate bridge and runtime ownership. |

For a complete accepted run, inspect `providerAudit` and its mapping hash.
`caseCounts` counts passed cases with provider-specific native observations.
`mappedCaseCounts` restricts them to each area's upstream suites. Missing
`requiredOfflineEvidence` or native request and event evidence for a provider
marked `missing` blocks acceptance. These counts establish exercised paths
only. Review support, platform gates and live verification independently.
Candidate and focused runs do not evaluate the accepted provider mapping.

The runner's `conformant` applies only to the selected suites. Inspect
`notAdoptedSuites` and the complete inventory separately: omitted suites do not
automatically make that Boolean false. Passing the selected manifest supports
only that claim. Conformance to the declared full provider scope requires all
applicable cases in that scope to be accounted for and passed. Out-of-scope
cases retain their rationale and are never counted as passes.

An upstream failure is not proof of a Swift defect. A mismatch is not permission
to weaken the original assertion. Triage fixture/setup and bridge fidelity
before repairing the owning Swift adapter. Route public-seam or cross-repository
changes through the existing decision boundary; an audit does not authorize
them implicitly. Do not shrink the declared scope after a failure to obtain a
passing conclusion.

## Complete offline CI and clean-cache reproduction

Use the repository-owned entry point with a new evidence directory:

```sh
python3 -B Scripts/Conformance/ci.py --output .build/ci-evidence
```

The output directory must not already exist, so an interrupted run cannot
publish an earlier successful report as current evidence. The GitHub workflow
in `.github/workflows/ci.yml` runs this entry point and uploads its evidence on
success or failure. Inspect that workflow for the selected runner architecture,
Xcode, Node and Python versions. Node must include its native headers for the
Swift parser bridge. Bound execution and performance claims to that recorded
platform; a pass on one architecture does not establish another architecture.
Keep earlier failures as evidence when the CI platform changes.

A job that never acquires a runner has no executed test evidence. Report the
provisioning failure separately and retain its run/annotation identity; it
cannot establish a source regression or an acceptance pass. Select any revised
CI platform explicitly, keep the full gate intact, and rerun it.

Every invocation starts with new temporary upstream, npm, SwiftPM and compiler
caches. It uses an allowlisted environment and separate package-manager
configuration, disables Git credential helpers, shared dependency fetching
caches and SwiftPM Keychain/netrc, and places manifest state in the fresh build
directory. It does not load App credentials. Tools already installed on the host and frozen
inputs committed to the repository are prerequisites, not previous acceptance
cache. Explicit Git HTTP routing can be supplied without inheriting account
configuration.

Bootstrap downloads public source and locked dependencies. For
`published-provider-data`, replay the pinned Git source with the integrity-checked
npm archive identified by `sourceArtifactManifest`. Schema 6 frozen inputs
use their own historical source and dependencies for regression testing.
For a schema 6 pin, the frozen responses supply the catalog directly.
The accepted entry point runs the
exact-pin signal, reporting/maintenance tests, Swift formatting, all native
tests with the reproduced catalog, and the full unchanged upstream/Swift
manifest with `--offline`. Test execution permits mocked transports and
loopback fixtures; offline acceptance does not mean dependency bootstrap can
run without network access. Do not change an upstream skip condition to force
an offline pass. Preserve fixed performance budgets as well. For platform
differences, distinguish native work from bridge conversion costs and URL/value
representation before editing the owning implementation; rerun the unchanged
assertions after the repair.

Keep these results distinct:

- `offlineConformant`: the complete reviewed manifest has Native evidence for
  all applicable executable cases, no unresolved gaps or source drift, and
  identical explained source/Swift skips. Focused runs cannot satisfy it.
- `conformant`: strict acceptance of the selected suites; skipped applicable
  cases keep this false even when offline acceptance succeeds.
- `outside_scope`: individually audited ownership exclusions, never passes.
- `not_executed`: unexecuted cases with their original conditions, never passes.

The bundle contains `evidence.json` with repository/upstream identity,
worktree cleanliness, toolchain/OS/CPU identity, commands and exit codes; `report.json`
with Swift/harness hashes, classifications and skip evidence; the raw source
and Swift results, Native invocation/dispatch evidence, the reproduced catalog,
and step logs. `SHA256SUMS` covers the retained files. Preserve failure evidence
and inspect the live CI console, which streams the same step output while it runs.
Preserve the failing exit code; a missing report or a successful upload cannot turn
a failed gate into acceptance. Do not upload build binaries, dependency caches,
local account files or credentials.

For a clean-cache claim, report the fresh-state invocation and its result.
Distinguish a local run with uncommitted changes from a hosted run at a
published commit. Consumer and iOS runtime acceptance remain separate gates;
this macOS job does not establish them.

## Live conditions and completion claims

Ordinary conformance uses synthetic credentials, replay fixtures, injected SDK
responses, or loopback servers. Inspect new suites before adoption for live
network or account requirements. Preserve the offline boundary; a missing
fixture must fail or remain unexecuted rather than contacting a provider.

Inspect each skipped case individually. Missing credentials, account access,
live generation, a platform condition, or an upstream skip are distinct
causes. State the exact condition needed to execute it; do not label every skip
as requiring a real provider. An authorized live run may supplement deterministic
evidence but cannot replace missing upstream assertions. Never migrate App
credentials or change Keychain trust to manufacture conformance evidence.

Report exact upstream/Swift revisions or source hashes, harness identity,
commands, adopted suite/case counts, separate reference and Swift results,
per-case gaps, unadopted suites with reasons, and the scope supported by the
evidence. Use existing machine-readable artifacts and the conversation rather
than creating extra narrative acceptance documents unless requested.

Distinguish these conclusions:

- The maintenance signals cover the checked-in revision/provenance state.
- The named upstream cases passed against Swift within the stated bridge
  boundary; any unexecuted applicable cases leave that scope incomplete.
- Native platform tests establish only the platforms and invariants exercised.
- AIReasoningCore/Dev App acceptance establishes consumer integration and
  usability under the tested conditions.

A usable published dependency may still have conformance gaps. No aggregate
green count, `YES` signal, App interaction, or selected-suite `conformant: true`
establishes universal parity beyond the declared executable coverage.
