import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("candidate", ROOT / "Scripts/Conformance/candidate.py")
CANDIDATE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CANDIDATE)


class CandidateConformanceTests(unittest.TestCase):
    def test_review_requires_both_exact_revisions(self):
        data = json.loads((ROOT / "Scripts/Conformance/candidate-v1.6.0.json").read_text())
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            manifests = repo / "Scripts/Conformance"
            manifests.mkdir(parents=True)
            for name, key in [("suites.json", "baseManifestSHA256"), ("scope-audit.json", "baseScopeAuditSHA256")]:
                path = manifests / name
                path.write_text("{}")
                data[key] = CANDIDATE.sha256(path)
            (manifests / "candidate-v1.6.0.json").write_text(json.dumps(data))
            other = {**data, "revision": "f" * 40}
            (manifests / "candidate-v1.6.1.json").write_text(json.dumps(other))
            self.assertEqual(CANDIDATE.profile(repo, data["revision"], data["baseRevision"]), data)
            self.assertEqual(CANDIDATE.profile(repo, other["revision"], other["baseRevision"]), other)
            (manifests / "candidate-v1.6.2.json").write_text(json.dumps(other))
            with self.assertRaisesRegex(ValueError, "unique"):
                CANDIDATE.profile(repo, other["revision"], other["baseRevision"])
            (manifests / "candidate-v1.6.2.json").unlink()
            for revision, base in [(data["revision"][:8], data["baseRevision"]), (data["revision"], "0" * 40)]:
                with self.assertRaisesRegex(ValueError, "exact candidate"):
                    CANDIDATE.profile(repo, revision, base)
            (manifests / "suites.json").write_text("changed")
            with self.assertRaisesRegex(ValueError, "rebasing"):
                CANDIDATE.profile(repo, data["revision"], data["baseRevision"])

    def test_unverified_tarball_cannot_write_candidate_model_data(self):
        with tempfile.TemporaryDirectory() as directory:
            upstream = Path(directory)
            tarball = upstream / "wrong.tgz"
            tarball.write_bytes(b"different release")
            with self.assertRaisesRegex(ValueError, "integrity mismatch"):
                CANDIDATE.prepare_catalog(upstream, tarball, {"publishedPackage": {"integrity": "sha512-invalid"}})
            self.assertFalse((upstream / "packages").exists())

    def test_inventory_rejects_unreviewed_or_missing_candidate_files(self):
        with tempfile.TemporaryDirectory() as directory:
            upstream = Path(directory)
            tests = upstream / "packages/ai/test"
            tests.mkdir(parents=True)
            manifest = {"suites": ["existing.test.ts"], "excludedSuites": {"retired.test.ts": "Outside scope"}}
            review = {"addSuites": ["new.test.ts"], "excludedSuites": {}, "removeExcludedSuites": ["retired.test.ts"]}
            for name in ["existing.test.ts", "new.test.ts"]:
                (tests / name).touch()
            self.assertEqual(CANDIDATE.inventory(upstream, manifest, review)["suites"],
                             ["existing.test.ts", "new.test.ts"])
            (tests / "other.test.ts").touch()
            with self.assertRaisesRegex(ValueError, "inventory"):
                CANDIDATE.inventory(upstream, manifest, review)
            (tests / "other.test.ts").unlink()
            (tests / "existing.test.ts").unlink()
            with self.assertRaisesRegex(ValueError, "inventory"):
                CANDIDATE.inventory(upstream, manifest, review)
            self.assertIn("retired.test.ts", manifest["excludedSuites"])
            retired = {**review, "removeSuites": ["existing.test.ts"]}
            self.assertEqual(CANDIDATE.inventory(upstream, manifest, retired)["suites"], ["new.test.ts"])
            self.assertEqual(manifest["suites"], ["existing.test.ts"])

    def test_mapping_changes_are_exact_repeatable_and_scoped_to_the_review(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "mapping.json"
            original = {"areas": [{"id": "a", "evidence": ["first"], "dependsOn": []},
                                  {"id": "b", "dependsOn": ["a"]}, {"id": "removed", "dependsOn": []}]}
            path.write_text(json.dumps(original))
            changes = {"update": {"a": {"set": {"id": "new"}, "append": {"evidence": ["next"]}},
                                  "b": {"set": {"dependsOn": ["new"]}}},
                       "remove": ["removed"], "add": [{"id": "a", "dependsOn": ["new"]}]}
            review = {"baseMappingSHA256": CANDIDATE.sha256(path), "mappingChanges": changes}
            mapped = CANDIDATE.reviewed_mapping(path, review)
            self.assertEqual([item["id"] for item in mapped["areas"]], ["new", "b", "a"])
            self.assertEqual(mapped["areas"][0]["evidence"], ["first", "next"])
            self.assertEqual(CANDIDATE.reviewed_mapping(path, review), mapped)
            self.assertEqual(json.loads(path.read_text()), original)
            for invalid in ({"add": [{"id": "a"}]}, {"remove": ["a"]}, {"update": {"absent": {}}},
                            {"update": {"a": {"append": {"evidence": ["first"]}}}},
                            {"renamee": {}}, {"remove": ["absent"]}):
                with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                    CANDIDATE.reviewed_mapping(path, {**review, "mappingChanges": invalid})
            path.write_text(json.dumps(mapped))
            with self.assertRaisesRegex(ValueError, "rebasing"):
                CANDIDATE.reviewed_mapping(path, review)

    def test_new_review_must_not_repeat_the_image_migration(self):
        path = ROOT / "UpstreamMappings/pi-ai.json"
        review = {"baseMappingSHA256": CANDIDATE.sha256(path), "mappingChanges": {}}
        self.assertEqual(CANDIDATE.reviewed_mapping(path, review), json.loads(path.read_text()))
        previous = json.loads((ROOT / "Scripts/Conformance/candidate-v1.8.0.json").read_text())
        with self.assertRaisesRegex(ValueError, "rebasing"):
            CANDIDATE.reviewed_mapping(path, previous)
