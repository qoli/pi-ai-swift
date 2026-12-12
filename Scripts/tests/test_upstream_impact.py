import importlib.util
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("impact", ROOT / "Scripts/analyze-upstream.py")
impact = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(impact)


class ImpactTests(unittest.TestCase):
    def test_paths_link_direct_owners_and_transitive_consumers(self):
        def area(name, deps):
            return dict(id=name, dependsOn=deps, upstreamPaths=[f"{name}.ts"],
                        upstreamTestPaths=[f"{name}.test.ts"], swiftPaths=[f"{name}.swift"],
                        plannedSwiftPaths=[], evidence=[f"Fixtures/{name}.json"], requiredGates=["swift-test"])

        areas = [area("wire", []), area("provider", ["wire"]), area("host", ["provider"]), area("other", [])]
        result = impact.impact(areas, {"wire.test.ts": "D", "new.ts": "A"})
        self.assertEqual(result["unmappedPaths"], ["new.ts"])
        self.assertEqual(result["affectedAreas"]["wire"]["changedPaths"], ["wire.test.ts"])
        self.assertEqual(result["affectedAreas"]["host"]["affectedDependencies"], ["provider"])
        self.assertEqual(result["affectedAreas"]["provider"]["evidence"], ["Fixtures/provider.json"])
        self.assertNotIn("other", result["affectedAreas"])
        self.assertEqual(impact.impact(areas, {})["affectedAreas"], {})

    def test_new_test_and_catalog_changes_remain_visible_without_an_owner(self):
        files = impact.changes(b"A\0packages/ai/test/sub/a.test.ts\0M\0packages/ai/catalog/a file.ts\0"
                               b"D\0packages/ai/test/b.test.ts\0M\0packages/cli/unrelated.ts\0M\0package-lock.json\0",
                               {"package-lock.json"})
        self.assertNotIn("packages/cli/unrelated.ts", files)
        self.assertIn("package-lock.json", files)
        self.assertEqual(files["packages/ai/catalog/a file.ts"], "M")
        self.assertEqual(files["packages/ai/test/sub/a.test.ts"], "A")
        self.assertEqual(files["packages/ai/test/b.test.ts"], "D")

    def test_inventory_changes_and_unknown_source_shapes(self):
        factories = ('import { sampleProvider } from "./example.ts";\n'
                     'export function builtinProviders(): Provider[] { return [sampleProvider(),]; }')
        types = ('export type KnownApi = "chat"; export type KnownImageApi = "image";'
                 'export type KnownClassifierApi = "a" | "b";')
        result = impact.inventory(factories, types)
        self.assertEqual(result["providers"], {"example"})
        self.assertEqual(result["KnownClassifierApi"], {"a", "b"})
        with self.assertRaises(ValueError):
            impact.inventory(factories.replace('sampleProvider(),', 'sampleProvider(), ...others,'), types)
        with self.assertRaises(ValueError):
            impact.inventory(factories, types.replace('"b"', 'OtherApi'))

    def test_reject_symbolic_and_abbreviated_targets(self):
        for target in ("HEAD", "a" * 7, "f" * 41):
            with self.assertRaises(ValueError):
                impact.commit(ROOT, target)
