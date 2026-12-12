---
name: pi-ai-swift-upstream-maintenance
description: Sync pi-ai-swift with earendil-works/pi, repair demonstrated semantic-port defects, or verify Swift conformance against exact upstream tests and fixtures. Use for upstream maintenance, drift checks, provider discrepancies, and semantic-port acceptance; follow the repository workflow and evidence gates.
---

# pi-ai-swift upstream maintenance

Use this skill for the specific native Swift semantic-port repository. Do not
apply it to ordinary AIReasoningCore integration work or generic Swift package
maintenance.

Upstream tests are the primary acceptance oracle for this translation project.
The same test inputs and assertions must exercise Swift-owned behavior. Running
the TypeScript implementation alone establishes the reference baseline, not
Swift conformance. Read [Conformance testing](references/conformance-testing.md)
when planning acceptance, adopting upstream cases, changing the bridge, or
assessing a conformance result.

For a complete offline CI or clean-cache reproduction task, use
`Scripts/Conformance/ci.py` as the executable entry point. The conformance
reference explains its bootstrap, evidence bundle, and separate strict and
offline acceptance criteria. Updating CI does not initiate upstream revision
sync or authorize changing original tests, skip conditions, or provider behavior.

## Repository and authority

1. Use the current checkout when it is `pi-ai-swift`; otherwise use
   `/Volumes/Data/Github/pi-ai-swift` when present.
2. Read that checkout's `AGENTS.md` and
   `prompts/pi-ai-upstream-maintenance.md` completely before acting. The repo
   prompt is the authoritative workflow for sync and defect repair. The
   conformance reference supplies testing criteria, not replacement maintenance
   classes, ownership boundaries, or terminal states.
3. Read `Upstream.lock.json` for the accepted repository and revision. Select
   only the requested operation:
   - **Revision sync:** use the supplied candidate; otherwise resolve the
     configured upstream default-branch `HEAD` read-only.
   - **Defect repair:** use the accepted revision and keep the pin. An unrelated
     latest-HEAD sync is not required.
   - **Conformance audit:** use the accepted revision unless another target was
     explicitly requested. Follow the conformance reference without implicitly
     initiating sync, implementation changes, or App/provider migration.

   Never infer a revision from a version string or local cache. Default to the
   accepted pin for conformance. For a requested candidate, use the exact
   reviewed base and target pair with `--candidate` as described in
   [Conformance testing](references/conformance-testing.md#reviewed-candidates).
   A missing or stale review is a gap. Never change the lock to run an audit.

## Invocation workflow

Announce the requested operation: upstream sync, defect repair, or conformance
audit. A request to edit this skill does not initiate repository maintenance.

Run the maintenance signal for the exact target. Use the candidate SHA for
a sync or candidate audit and the accepted SHA for repair or accepted replay.

```sh
./Scripts/check-upstream.sh --candidate <full-commit>
```

- For routine sync, `YES` ends the version check when no known defect is in scope.
- For defect repair, continue regardless of `YES`: it verifies checked-in
  evidence, not the absence of undiscovered or reported semantic defects. Follow
  the repo prompt's defect-repair workflow, including a discriminating regression
  and field/event invariants. Preserve the pin and unrelated work.
- For a conformance audit, continue to the upstream/Swift comparison. A
  different SHA produces `NO` by design. An audit leaves the pin in place
  regardless of that signal. Report the candidate result separately from
  accepted-version verification.
- For routine sync on `NO`, follow `prompts/pi-ai-upstream-maintenance.md` through upstream-intent
  analysis, modification planning, implementation, maintenance-artifact
  updates, and final acceptance. Do not stop after presenting the plan when the
  remaining work is authorized Class A/B maintenance.

For revision sync, after fetching the candidate, run
`python3 -B Scripts/analyze-upstream.py --upstream "$checkout" --candidate "$candidate"`
against a Git repository containing both commits. It reads the two trees
without switching revisions. Review direct owners, dependent areas, new
suites, unmapped files, and provider and protocol changes. The impact report
uses accepted mappings. Check the published catalog and upstream intent
separately before classifying changes or moving the pin.

The signal is not a diagnosis. Never edit, bypass, or weaken it to obtain
`YES`. Use `--explain` only to diagnose the accepted checked-in state.

When a mismatch is found, distinguish a reference failure, bridge defect,
unrepresented interface, wrong provider dispatch, and Swift semantic defect
before choosing a repair. Keep the original upstream assertions intact.

## Boundaries

- Preserve unrelated worktree changes.
- Keep provider behavior inside pi-ai-swift; do not move wire or authorization
  fixes into AIReasoningCore.
- Apply the repository ownership filter before A/B/C/D classification. The
  upstream TypeScript package is broader than the Swift provider kernel.
- Do not treat upstream `Context`, `TranscriptContext`, system-prompt sections,
  tool availability history, transcript persistence, or assistant-frame
  utilities as automatic Swift port targets. AIReasoningCore or the host owns
  assembling those concerns into `ProviderRequest`.
- If a provider capability needs information absent from the current request
  seam, record a cross-repository gate; do not enlarge the public seam during
  ordinary upstream maintenance.
- Add no provider, model, endpoint, protocol, authentication, retry,
  execution-mode, or data fallback.
- Do not use credentials, make billable calls, commit, push, tag, publish, or
  release unless separately authorized.
- A policy/security/public-seam decision, required live-account evidence, or
  platform-incompatible upstream behavior is a terminal decision boundary, not
  permission to substitute behavior.

## Completion

For sync, both accepted and exact-candidate signals must return `YES` before
claiming compatibility. For defect repair, verify the accepted signal and exact
accepted-revision signal, plus the repo prompt's regression and deterministic
gates; report compatibility only for the repaired scope. Report mode, revisions,
field/event invariant, source-derived evidence, red/green or mutation result,
remaining gaps, pin movement, and terminal state. Distinguish local consumer
verification from published dependency integration.

For conformance, report the exact upstream revision, Swift/harness identity,
selected suites and cases, reference and Swift results, native execution
evidence, skips and their actual causes, and all unadopted suites. Scope the
claim to the cases exercised. A passing selected subset and a usable consumer
integration do not establish complete conformance; required unexecuted cases,
bridge/interface gaps, and unadopted applicable cases remain acceptance gaps.
When the user requests the offline criterion, completion requires the full
reviewed manifest to satisfy `offlineConformant`, with matching explained skips
retained as `not_executed`. Report strict `conformant` separately; its remaining
false value does not block an explicitly scoped offline task. A strict or live
acceptance request must not be silently reinterpreted as offline completion.
