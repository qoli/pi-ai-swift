import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import unittest
import tempfile


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("conformance", ROOT / "Scripts/Conformance/run.py")
CONFORMANCE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CONFORMANCE)


class ConformanceReportingTests(unittest.TestCase):
    def test_native_link_inputs_accept_nested_and_aggregate_swiftpm_layouts(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files = [root / 'libzstd.build/flat.o', root / 'libzstd.build/lib/common/zstd_common.c.o',
                     root / 'libzstd.build/lib/decompress/zstd_decompress.c.o']
            for file in files:
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_bytes(b'fixture object')
            self.assertEqual(CONFORMANCE.target_object_files(root, 'libzstd'), sorted(files))
            aggregate = root / 'libzstd.o'
            aggregate.write_bytes(b'aggregate fixture object')
            self.assertEqual(CONFORMANCE.target_object_files(root, 'libzstd'), [aggregate])
            self.assertEqual(CONFORMANCE.target_object_files(root, 'missing'), [])

    def offline_report(self):
        evidence = {"explained": True, "location": {"line": 7},
                    "conditionalSkips": [{"line": 4, "expression": "!fixtureCredential", "sourceSHA256": "a" * 64}],
                    "explicitSkips": []}
        return {"sourceStableDuringRun": True, "casePattern": None,
                "exitCodes": {"upstream": 0, "swift": 0}, "suites": [{"path": "fixture.test.ts"}],
                "suiteResults": {name: [{"path": "fixture.test.ts"}] for name in ("upstream", "swift")},
                "reviewedInventoryCounts": {"adoptedByManifest": 1, "notYetAdopted": 0},
                "cases": [{"conformanceStatus": "passed"},
                          {"conformanceStatus": "not_executed", "upstreamStatus": "skipped", "status": "skipped",
                           "skipEvidence": {"upstream": copy.deepcopy(evidence), "swift": copy.deepcopy(evidence)}}]}

    def test_offline_acceptance_keeps_identical_explained_skips_unexecuted(self):
        report = self.offline_report()
        before = copy.deepcopy(report)
        self.assertTrue(CONFORMANCE.offline_conformant(report))
        self.assertEqual(report, before)
        self.assertEqual(report["cases"][1]["conformanceStatus"], "not_executed")

    def test_offline_acceptance_rejects_one_sided_or_different_skip_evidence(self):
        for change in ["status", "location", "condition", "hash", "unexplained"]:
            with self.subTest(change=change):
                report = self.offline_report()
                case = report["cases"][1]
                evidence = case["skipEvidence"]["swift"]
                if change == "status": case["status"] = "passed"
                elif change == "location": evidence["location"]["line"] = 8
                elif change == "condition": evidence["conditionalSkips"][0]["expression"] = "different"
                elif change == "hash": evidence["conditionalSkips"][0]["sourceSHA256"] = "b" * 64
                else: evidence["explained"] = False
                self.assertFalse(CONFORMANCE.offline_conformant(report))

    def test_offline_acceptance_requires_all_native_gates_and_the_full_manifest(self):
        for change in ["source", "pattern", "exit", "suite", "unadopted", "bridge_gap", "interface_gap", "mismatch"]:
            with self.subTest(change=change):
                report = self.offline_report()
                if change == "source": report["sourceStableDuringRun"] = False
                elif change == "pattern": report["casePattern"] = "selected"
                elif change == "exit": report["exitCodes"]["swift"] = 1
                elif change == "suite": report["reviewedInventoryCounts"]["adoptedByManifest"] = 2
                elif change == "unadopted": report["reviewedInventoryCounts"]["notYetAdopted"] = 1
                else: report["cases"][0]["conformanceStatus"] = change
                self.assertFalse(CONFORMANCE.offline_conformant(report))

    def test_offline_acceptance_requires_both_runners_to_collect_every_selected_file(self):
        report = self.offline_report()
        self.assertTrue(CONFORMANCE.offline_conformant(report))
        missing = copy.deepcopy(report)
        del missing["suiteResults"]
        self.assertFalse(CONFORMANCE.offline_conformant(missing))
        for implementation in report["suiteResults"]:
            partial = copy.deepcopy(report)
            partial["suiteResults"][implementation].clear()
            self.assertFalse(CONFORMANCE.offline_conformant(partial))

    def test_offline_acceptance_rejects_duplicate_suite_selection(self):
        report = self.offline_report()
        report["suites"] *= 2
        report["reviewedInventoryCounts"]["adoptedByManifest"] = 2
        self.assertFalse(CONFORMANCE.offline_conformant(report))

    def test_evidence_identity_detects_source_changes_between_build_and_report(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "Sources/PiAIProviderRuntime/Test.swift"
            source.parent.mkdir(parents=True)
            source.write_text("let value = 1")
            (root / "Package.swift").write_text("// fixture package")
            (root / "Package.resolved").write_text('{"pins": []}')
            (root / "Scripts/Conformance").mkdir(parents=True)
            before = CONFORMANCE.evidence_digests(root)
            source.write_text("let value = 2")
            self.assertNotEqual(before, CONFORMANCE.evidence_digests(root))
            before = CONFORMANCE.evidence_digests(root)
            (root / "Package.resolved").write_text('{"pins": [{"revision": "changed"}]}')
            self.assertNotEqual(before, CONFORMANCE.evidence_digests(root))

    def setUp(self):
        self.upstream = Path("/fixture-upstream")
        self.file = str(self.upstream / "packages/ai/test/schema.test.ts")
        self.case = {"ancestorTitles": ["schema"], "title": "preserves input", "status": "passed"}
        result = {"testResults": [{"name": self.file, "assertionResults": [self.case]}]}
        self.reports = {"upstream": copy.deepcopy(result), "swift": copy.deepcopy(result)}
        self.call = {"file": self.file, "test": "schema > preserves input", "protocol": "anthropic-messages", "operation": "encode"}

    def evaluate(self, calls):
        original = [{"file": self.file, "test": "schema > preserves input", "operation": "stream"}]
        return CONFORMANCE.evaluate(self.upstream, self.reports, calls, {"upstream": 0, "swift": 0}, original)[0]

    def test_original_test_pass_with_swift_execution_is_accepted(self):
        self.assertTrue(self.evaluate([self.call]))

    def test_classifier_requires_its_own_native_operation_and_protocol(self):
        original = [{"file": self.file, "test": "schema > preserves input",
                     "operation": "classify", "protocol": "typesafe-system-one"}]
        for entrypoint, protocol, expected in [
            ("classify", "typesafe-system-one", "passed"),
            ("helper", "typesafe-system-one", "dispatch_mismatch"),
            ("classify", "openai-decisions", "dispatch_mismatch"),
        ]:
            call = {**self.call, "operation": "classify", "entrypoint": entrypoint, "protocol": protocol}
            conformant, cases = CONFORMANCE.evaluate(self.upstream, self.reports, [call],
                {"upstream": 0, "swift": 0}, original)
            self.assertEqual(cases[0]["conformanceStatus"], expected)
            self.assertEqual(conformant, expected == "passed")

    def test_caller_identity_assembly_remains_visible_without_requiring_a_duplicate_native_call(self):
        original = [{"file": self.file, "test": "schema > preserves input", "operation": "stream",
                     "protocol": "anthropic-messages"},
                    {"file": self.file, "test": "schema > preserves input", "operation": "identity.merge",
                     "ownership": "caller"}]
        call = {**self.call, "entrypoint": "stream", "streamID": "one"}
        conformant, cases = CONFORMANCE.evaluate(self.upstream, self.reports, [call, {**call, "operation": "decode"}],
            {"upstream": 0, "swift": 0}, original)
        self.assertTrue(conformant)
        self.assertEqual(cases[0]["upstreamCallerOperations"], ["identity.merge"])
        for operation in ["identity.merge", "stream"]:
            required = {**original[1], "operation": operation,
                        "ownership": "provider" if operation == "identity.merge" else "caller"}
            self.assertFalse(CONFORMANCE.evaluate(self.upstream, self.reports, [],
                {"upstream": 0, "swift": 0}, [required])[0])

    def test_transport_assertion_caught_by_provider_cannot_count_as_conformance(self):
        assertion = {**self.call, "operation": "assertion", "failure": {
            "code": "bridgeAssertion", "operation": "conformance.fixture.assertion",
            "message": "expected request header was missing",
        }}
        original = [{"file": self.file, "test": "schema > preserves input", "operation": "stream"}]
        conformant, cases = CONFORMANCE.evaluate(
            self.upstream, self.reports, [self.call, assertion],
            {"upstream": 0, "swift": 0}, original)
        self.assertFalse(conformant)
        self.assertEqual(cases[0]["conformanceStatus"], "mismatch")
        self.assertEqual(cases[0]["nativeFailures"], [])
        self.assertEqual(cases[0]["bridgeFailures"], [assertion["failure"]])

    def test_typescript_pass_through_is_not_swift_conformance(self):
        self.assertFalse(self.evaluate([]))
        self.assertFalse(self.evaluate([{"file": self.file, "protocol": "anthropic-messages"}]))
        self.assertFalse(self.evaluate([{**self.call, "operation": "catalog"}]))

    def test_skip_audit_preserves_unexecuted_status_and_observes_the_actual_condition(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "case.test.ts"
            source.write_text('describe.skipIf(!configured)("group", () => {\n'
                              '  it("conditional", () => {});\n'
                              '  it.skip("conditional", () => {});\n});\n')
            conditional = {"ancestorTitles": ["group"], "title": "conditional", "status": "skipped",
                           "location": {"line": 2, "column": 3}}
            explicit = {**conditional, "location": {"line": 3, "column": 3}}
            reports = {key: {"testResults": [{"name": str(source), "assertionResults": [conditional, explicit]}]}
                       for key in ["upstream", "swift"]}
            observation = {"file": str(source), "line": 1, "declaration": "describe", "title": "group"}
            observed = {key: [{**observation, "skipped": value}] for key, value in [("upstream", True), ("swift", False)]}
            evidence = CONFORMANCE.skip_evidence(root, reports, observed)
            self.assertTrue(evidence[(source.name, "group > conditional", 0)]["upstream"]["explained"])
            self.assertEqual(evidence[(source.name, "group > conditional", 0)]["upstream"]["conditionalSkips"][0]["expression"], "!configured")
            self.assertFalse(evidence[(source.name, "group > conditional", 0)]["swift"]["explained"])
            self.assertEqual(evidence[(source.name, "group > conditional", 0)]["upstream"]["location"]["line"], 2)
            self.assertEqual(evidence[(source.name, "group > conditional", 1)]["upstream"]["location"]["line"], 3)
            self.assertTrue(evidence[(source.name, "group > conditional", 1)]["swift"]["explicitSkips"])
            conformant, cases = CONFORMANCE.evaluate(root, reports, [], {"upstream": 0, "swift": 0})
            self.assertFalse(conformant)
            self.assertEqual([case["conformanceStatus"] for case in cases], ["not_executed", "not_executed"])

    def evaluate_dispatch(self, calls):
        original = [{"file": self.file, "test": "schema > preserves input", "operation": "stream",
                     "protocol": "anthropic-messages"}]
        return CONFORMANCE.evaluate(
            self.upstream, self.reports, calls, {"upstream": 0, "swift": 0}, original)

    def test_matching_wire_dispatch_can_pass(self):
        start = {**self.call, "entrypoint": "stream", "streamID": "one"}
        finish = {**start, "operation": "decode"}
        self.assertTrue(self.evaluate_dispatch([start, finish])[0])
        for code in ("cancelled", "providerError"):
            self.assertTrue(self.evaluate_dispatch([start, {**finish, "failure": {"code": code}}])[0])

    def test_stream_records_must_pair_in_order_within_each_call(self):
        start = {**self.call, "entrypoint": "stream", "streamID": "one"}
        finish = {**start, "operation": "decode"}
        second = {**start, "streamID": "two"}
        end = {**finish, "streamID": "two"}
        original = {"file": self.file, "test": "schema > preserves input", "operation": "stream",
                    "protocol": "anthropic-messages"}
        self.assertTrue(CONFORMANCE.evaluate(self.upstream, self.reports, [start, second, end, finish],
                                             {"upstream": 0, "swift": 0}, [original, original])[0])
        for records in ([start], [finish], [finish, start], [start, end], [start, start, finish],
                        [start, finish, finish], [start, finish, start, finish],
                        [start, second, finish], [start, second, finish, finish],
                        [{**start, "providerID": "a"}, {**finish, "providerID": "b"}],
                        [{**start, "streamID": None}, {**finish, "streamID": None}],
                        [start, {**finish, "entrypoint": "helper"}]):
            with self.subTest(records=records):
                ok, cases = self.evaluate_dispatch(records)
                self.assertFalse(ok)
                self.assertEqual(cases[0]["conformanceStatus"], "bridge_gap")
                self.assertFalse(CONFORMANCE.offline_conformant({
                    **self.offline_report(), "cases": [{"conformanceStatus": "passed"}, *cases]}))

    def test_repeated_dispatch_cannot_lose_an_entire_native_stream(self):
        original = {"file": self.file, "test": "schema > preserves input", "operation": "stream",
                    "protocol": "anthropic-messages"}
        start = {**self.call, "entrypoint": "stream", "streamID": "one"}
        ok, cases = CONFORMANCE.evaluate(self.upstream, self.reports, [start, {**start, "operation": "decode"}],
                                         {"upstream": 0, "swift": 0}, [original, original])
        self.assertFalse(ok)
        self.assertEqual(cases[0]["conformanceStatus"], "bridge_gap")

    def test_only_synchronous_missing_auth_can_end_before_dispatch(self):
        rejection = {**self.call, "entrypoint": "stream", "operation": "preflight",
                     "streamID": "one", "failure": {"code": "missingCredential"}}
        self.assertTrue(self.evaluate_dispatch([rejection])[0])
        self.assertFalse(self.evaluate_dispatch([{**rejection, "failure": {"code": "providerError"}}])[0])
        self.assertFalse(self.evaluate_dispatch([{**rejection, "operation": "encode"}])[0])

    def test_passing_assertions_cannot_hide_wrong_wire_dispatch(self):
        call = {**self.call, "entrypoint": "stream", "protocol": "openai-responses"}
        conformant, cases = self.evaluate_dispatch([call])
        self.assertFalse(conformant)
        self.assertEqual(cases[0]["conformanceStatus"], "dispatch_mismatch")
        self.assertEqual(cases[0]["missingSwiftProtocols"], ["anthropic-messages"])

    def test_helper_probe_cannot_stand_in_for_the_selected_wire_dispatch(self):
        calls = [
            {**self.call, "entrypoint": "helper"},
            {**self.call, "entrypoint": "stream", "protocol": "openai-responses"},
        ]
        conformant, cases = self.evaluate_dispatch(calls)
        self.assertFalse(conformant)
        self.assertEqual(cases[0]["missingSwiftProtocols"], ["anthropic-messages"])

    def test_unrequested_wire_dispatch_is_not_conformance(self):
        calls = [
            {**self.call, "entrypoint": "stream"},
            {**self.call, "entrypoint": "stream", "protocol": "openai-responses"},
        ]
        conformant, cases = self.evaluate_dispatch(calls)
        self.assertFalse(conformant)
        self.assertEqual(cases[0]["unexpectedSwiftProtocols"], ["openai-responses"])

    def test_duplicate_original_case_cannot_disappear(self):
        self.reports["upstream"]["testResults"][0]["assertionResults"].append(copy.deepcopy(self.case))
        self.assertFalse(self.evaluate([self.call]))
        original = [{"file": self.file, "test": "schema > preserves input", "operation": "stream"}]
        _, cases = CONFORMANCE.evaluate(
            self.upstream, self.reports, [self.call], {"upstream": 0, "swift": 0}, original)
        self.assertEqual(len(cases), 2)
        self.assertEqual(cases[-1]["status"], "missing")
        self.assertEqual(cases[-1]["conformanceStatus"], "collection_mismatch")

    def test_swift_only_case_is_a_collection_difference_even_when_skipped(self):
        self.reports["swift"]["testResults"][0]["assertionResults"].append(
            {**self.case, "title": "different model", "status": "skipped"})
        conformant, cases = CONFORMANCE.evaluate(
            self.upstream, self.reports, [], {"upstream": 0, "swift": 0})
        self.assertFalse(conformant)
        self.assertEqual(cases[-1]["upstreamStatus"], "missing")
        self.assertEqual(cases[-1]["conformanceStatus"], "collection_mismatch")

    def test_duplicate_case_cannot_reuse_another_instances_native_evidence(self):
        for implementation in ["upstream", "swift"]:
            self.reports[implementation]["testResults"][0]["assertionResults"] = [
                {**self.case, "meta": {"piConformanceInstanceID": identity}}
                for identity in ["first", "second"]
            ]
        original = [{"file": self.file, "test": "schema > preserves input", "operation": "stream",
                     "caseInstanceID": identity} for identity in ["first", "second"]]
        conformant, cases = CONFORMANCE.evaluate(
            self.upstream, self.reports, [{**self.call, "caseInstanceID": "first"}],
            {"upstream": 0, "swift": 0}, original)
        self.assertFalse(conformant)
        self.assertEqual([case["conformanceStatus"] for case in cases], ["passed", "bridge_gap"])

    def test_duplicate_case_without_instance_identity_cannot_share_name_only_evidence(self):
        for implementation in ["upstream", "swift"]:
            self.reports[implementation]["testResults"][0]["assertionResults"] *= 2
        original = [{"file": self.file, "test": "schema > preserves input", "operation": "stream"}]
        conformant, cases = CONFORMANCE.evaluate(
            self.upstream, self.reports, [self.call], {"upstream": 0, "swift": 0}, original)
        self.assertFalse(conformant)
        self.assertEqual([case["conformanceStatus"] for case in cases], ["bridge_gap", "bridge_gap"])

    def test_formal_run_requires_instance_identity_even_for_unique_names(self):
        original = [{"file": self.file, "test": "schema > preserves input", "operation": "stream"}]
        conformant, _ = CONFORMANCE.evaluate(
            self.upstream, self.reports, [self.call], {"upstream": 0, "swift": 0}, original,
            require_case_instances=True)
        self.assertFalse(conformant)

    def test_instance_identity_is_local_to_each_implementation(self):
        self.reports["upstream"]["testResults"][0]["assertionResults"][0]["meta"] = {
            "piConformanceInstanceID": "source-instance"}
        self.reports["swift"]["testResults"][0]["assertionResults"][0]["meta"] = {
            "piConformanceInstanceID": "native-instance"}
        original = [{"file": self.file, "test": "schema > preserves input", "operation": "stream",
                     "caseInstanceID": "source-instance"}]
        conformant, cases = CONFORMANCE.evaluate(
            self.upstream, self.reports, [{**self.call, "caseInstanceID": "native-instance"}],
            {"upstream": 0, "swift": 0}, original, require_case_instances=True)
        self.assertTrue(conformant)
        self.assertEqual(cases[0]["upstreamCaseInstanceID"], "source-instance")
        self.assertEqual(cases[0]["swiftCaseInstanceID"], "native-instance")

    def test_catalog_lookup_cannot_substitute_for_reasoning_metadata_computation(self):
        original = [{"file": self.file, "test": "schema > preserves input", "operation": operation}
                    for operation in ["catalog", "catalog.reasoning"]]
        call = {**self.call, "operation": "catalog"}
        conformant, cases = CONFORMANCE.evaluate(
            self.upstream, self.reports, [call], {"upstream": 0, "swift": 0}, original)
        self.assertFalse(conformant)
        self.assertEqual(cases[0]["missingSwiftOperations"], ["catalog.reasoning"])

    def test_cached_value_requires_its_actual_native_origin(self):
        origin = {"id": "catalog-result", "sha256": "a" * 64}
        access = {**self.call, "operation": "catalog", "entrypoint": "value-access", "valueOrigin": origin}
        producer = {**self.call, "test": None, "operation": "catalog", "entrypoint": "value-produced",
                    "valueOrigin": origin}
        original = [{"file": self.file, "test": "schema > preserves input", "operation": "catalog"}]
        for production, expected in [
            ([], False), ([producer], True),
            ([{**producer, "file": self.file + ".other"}], False),
            ([{**producer, "valueOrigin": {**origin, "sha256": "b" * 64}}], False),
        ]:
            conformant, cases = CONFORMANCE.evaluate(
                self.upstream, self.reports, [*production, access],
                {"upstream": 0, "swift": 0}, original)
            self.assertEqual(conformant, expected)
            if expected:
                self.assertEqual(cases[0]["swiftValueAccesses"], 1)
                self.assertEqual(cases[0]["swiftOperationInvocations"], 0)

    def test_audited_caller_case_is_visible_and_is_not_a_native_pass(self):
        audit = {("packages/ai/test/schema.test.ts", "schema > preserves input", 0): {"rule": "caller"}}
        conformant, cases = CONFORMANCE.evaluate(
            self.upstream, self.reports, [], {"upstream": 0, "swift": 0}, scope_audit=audit)
        self.assertFalse(conformant)
        self.assertEqual(cases[0]["conformanceStatus"], "outside_scope")
        self.assertEqual(cases[0]["swiftInvocations"], 0)
        self.assertEqual(cases[0]["scopeAudit"], {"rule": "caller"})

    def test_scope_audit_cannot_hide_provider_behavior_or_assertion_failures(self):
        audit = {("packages/ai/test/schema.test.ts", "schema > preserves input", 0): {"rule": "caller"}}
        original = [{"file": self.file, "test": "schema > preserves input", "operation": "stream"}]
        conformant, cases = CONFORMANCE.evaluate(
            self.upstream, self.reports, [self.call], {"upstream": 0, "swift": 0}, original, scope_audit=audit)
        self.assertFalse(conformant)
        self.assertEqual(cases[0]["conformanceStatus"], "scope_audit_conflict")
        self.reports["swift"]["testResults"][0]["assertionResults"][0]["status"] = "failed"
        conformant, cases = CONFORMANCE.evaluate(
            self.upstream, self.reports, [], {"upstream": 0, "swift": 1}, scope_audit=audit)
        self.assertFalse(conformant)
        self.assertEqual(cases[0]["conformanceStatus"], "mismatch")

    def test_scope_audit_is_bound_to_original_tests_source_and_prior_ownership_rules(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory) / "repo"
            upstream = Path(directory) / "upstream"
            contract = repo / "AGENTS.md"
            contract.parent.mkdir(parents=True)
            contract.write_text("Provider runtime ownership contract")
            test = upstream / "packages/ai/test/schema.test.ts"
            test.parent.mkdir(parents=True)
            test.write_text("unchanged upstream test")
            source = upstream / "packages/ai/src/caller.ts"
            source.parent.mkdir(parents=True)
            source.write_text("export function recover() {}")
            sha = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
            reason = "Outside provider scope: caller recovery"
            manifest = {"suites": ["schema.test.ts"], "excludedSuites": {"retry.test.ts": reason}}
            audit = {"schemaVersion": 1, "upstreamRevision": "0" * 40,
                     "contract": {"path": "AGENTS.md", "sha256": sha(contract)},
                     "rules": {"caller": {"existingSuiteRules": [{"suite": "retry.test.ts",
                         "sha256": hashlib.sha256(reason.encode()).hexdigest()}]}},
                     "cases": [{"upstreamTest": "packages/ai/test/schema.test.ts", "name": "case", "occurrence": 0,
                         "testSHA256": sha(test), "rule": "caller", "references": [{"path": "packages/ai/src/caller.ts",
                             "symbol": "recover", "sha256": sha(source)}]}]}
            path = repo / "Scripts/Conformance/scope-audit.json"
            path.parent.mkdir(parents=True)
            path.write_text(json.dumps(audit))
            self.assertEqual(len(CONFORMANCE.load_scope_audit(repo, upstream, manifest, "0" * 40)), 1)
            added = {**audit["cases"][0], "name": "new caller case"}
            candidate = {"baseRevision": "0" * 40, "revision": "1" * 40,
                         "scopeCaseAdditions": [added], "scopeSourceHashes": {},
                         "scopeRuleReplacements": {}}
            self.assertEqual(len(CONFORMANCE.load_scope_audit(
                repo, upstream, manifest, "1" * 40, candidate=candidate)), 2)
            candidate["scopeCaseAdditions"] = [audit["cases"][0]]
            with self.assertRaisesRegex(ValueError, "Duplicate"):
                CONFORMANCE.load_scope_audit(repo, upstream, manifest, "1" * 40, candidate=candidate)
            candidate["scopeCaseAdditions"] = [{**added, "testSHA256": "f" * 64}]
            with self.assertRaisesRegex(ValueError, "source drift"):
                CONFORMANCE.load_scope_audit(repo, upstream, manifest, "1" * 40, candidate=candidate)
            for changed in [contract, test, source]:
                original = changed.read_bytes()
                changed.write_text("changed")
                with self.assertRaises(ValueError):
                    CONFORMANCE.load_scope_audit(repo, upstream, manifest, "0" * 40)
                changed.write_bytes(original)
            manifest["excludedSuites"]["retry.test.ts"] = "Outside scope changed"
            with self.assertRaises(ValueError):
                CONFORMANCE.load_scope_audit(repo, upstream, manifest, "0" * 40)

    def test_skipped_failed_or_unrepresentable_cases_are_not_passes(self):
        for implementation, status in [("upstream", "failed"), ("swift", "skipped")]:
            with self.subTest(implementation=implementation, status=status):
                self.reports[implementation]["testResults"][0]["assertionResults"][0]["status"] = status
                self.assertFalse(self.evaluate([self.call]))
                self.reports[implementation]["testResults"][0]["assertionResults"][0]["status"] = "passed"
        call = {**self.call, "unrepresentedCapabilities": ["raw-response-hook"]}
        self.assertFalse(self.evaluate([call]))

    def test_upstream_case_status_is_matched_by_name_when_order_changes(self):
        second = {**self.case, "title": "second", "status": "failed"}
        self.reports["upstream"]["testResults"][0]["assertionResults"].append(second)
        self.reports["swift"]["testResults"][0]["assertionResults"].insert(0, copy.deepcopy(second))
        _, cases = CONFORMANCE.evaluate(self.upstream, self.reports, [], {"upstream": 1, "swift": 1})
        self.assertEqual([case["upstreamStatus"] for case in cases], ["failed", "passed"])

    def test_javascript_heap_success_cannot_count_as_swift_heap_evidence(self):
        call = {**self.call, "unrepresentedCapabilities": ["swift-process-heap-observer"]}
        original = [{"file": self.file, "test": "schema > preserves input", "operation": "stream"}]
        conformant, cases = CONFORMANCE.evaluate(
            self.upstream, self.reports, [call], {"upstream": 0, "swift": 0}, original)
        self.assertFalse(conformant)
        self.assertEqual(cases[0]["status"], "passed")
        self.assertEqual(cases[0]["conformanceStatus"], "interface_gap")


if __name__ == "__main__":
    unittest.main()


class ProviderMappingTests(unittest.TestCase):
    def setUp(self):
        self.area = {"id": "provider-a", "providerID": "a", "status": "partial",
                     "supportDisposition": "planned", "liveVerificationStatus": "notRun",
                     "requiredGates": ["swift-test"], "upstreamTestPaths": ["a.test.ts"],
                     "requiredOfflineEvidence": ["request", "response"]}
        self.case = {"conformanceStatus": "passed", "upstreamTest": "a.test.ts",
                     "observedProviders": {"a": ["request", "response"]}}

    def test_mapping_uses_only_passed_native_observations_from_mapped_suites(self):
        audit = CONFORMANCE.provider_audit([self.area], [self.case])
        self.assertFalse(audit["conflicts"])
        self.assertEqual(audit["providers"]["provider-a"]["caseCounts"], {"request": 1, "response": 1})
        self.assertEqual(audit["providers"]["provider-a"]["supportDisposition"], "planned")
        for change in ({"conformanceStatus": "outside_scope"}, {"conformanceStatus": "not_executed"},
                       {"conformanceStatus": "bridge_gap"}, {"upstreamTest": "unrelated.test.ts"},
                       {"observedProviders": {"b": ["request", "response"]}},
                       {"observedProviders": {"a": ["catalog", "request"]}}):
            with self.subTest(change=change):
                self.assertTrue(CONFORMANCE.provider_audit([self.area], [{**self.case, **change}])["conflicts"])

    def test_missing_status_conflicts_with_native_transport_but_not_catalog_alone(self):
        area = {**self.area, "status": "missing", "requiredOfflineEvidence": []}
        audit = CONFORMANCE.provider_audit([area], [self.case])
        self.assertIn("provider-a", audit["conflicts"])
        report = ConformanceReportingTests().offline_report()
        self.assertFalse(CONFORMANCE.offline_conformant({**report, "providerAudit": audit}))
        catalog = {**self.case, "observedProviders": {"a": ["catalog"]}}
        self.assertFalse(CONFORMANCE.provider_audit([area], [catalog])["conflicts"])

    def test_observations_do_not_infer_consumption_from_a_test_name_or_protocol(self):
        calls = [{"operation": "catalog", "protocol": "a"},
                 {"operation": "encode", "entrypoint": "stream", "providerID": "a"},
                 {"operation": "decode", "entrypoint": "helper", "providerID": "a", "eventObserved": True}]
        self.assertEqual(CONFORMANCE.provider_observations(calls, {"stream"}), {})
        calls.extend([{"operation": "decode", "entrypoint": "stream", "providerID": "a",
                       "requestObserved": True, "failure": {"code": "cancelled"}},
                      {"operation": "environment.api-key", "providerID": "a"}])
        self.assertEqual(CONFORMANCE.provider_observations(calls, {"stream"}), {"a": ["failure", "request"]})
