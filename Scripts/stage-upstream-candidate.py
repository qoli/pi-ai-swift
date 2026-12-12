#!/usr/bin/env python3
"""Prepare a disposable acceptance package without changing the accepted checkout's lock."""
import argparse
import datetime
import hashlib
import json
import re
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Scripts/Conformance"))
from candidate import inventory, profile, reviewed_mapping
from run import reviewed_scope


def write(path, data):
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n")


def stage(output, upstream, revision):
    lock = json.loads((ROOT / "Upstream.lock.json").read_text())
    review = profile(ROOT, revision, lock["revision"])
    actual = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=upstream, text=True).strip()
    if actual != revision or subprocess.check_output(["git", "status", "--porcelain"], cwd=upstream):
        raise ValueError("Acceptance staging requires the clean exact candidate checkout")
    mapping = reviewed_mapping(ROOT / "UpstreamMappings/pi-ai.json", review)
    manifest = inventory(upstream, json.loads((ROOT / "Scripts/Conformance/suites.json").read_text()), review)
    audit = reviewed_scope(ROOT, revision, review)
    output.mkdir(parents=True)
    for name in ["Package.swift", "Package.resolved", "AGENTS.md", "LICENSE", "NOTICE", "Upstream.lock.json"]:
        shutil.copyfile(ROOT / name, output / name)
    for name in ["Sources", "Tests", "Scripts", "Fixtures", "UpstreamMappings"]:
        shutil.copytree(ROOT / name, output / name, ignore=shutil.ignore_patterns("__pycache__"))
    resource = output / "Sources/PiAIProviderRuntime/Resources/BuiltinCatalog.json"
    subprocess.run(["node", str(ROOT / "Scripts/generate-source-catalog.mjs"), str(upstream),
                    str(ROOT / f"Scripts/Conformance/candidate-v{review['version']}.json"), str(resource)], check=True)
    write(output / "Scripts/Conformance/suites.json", manifest)
    write(output / "Scripts/Conformance/scope-audit.json", audit)
    mapping_path = output / "UpstreamMappings/pi-ai.json"
    for area in mapping["areas"]:
        for evidence in area["evidence"]:
            relative = evidence.split("#", 1)[0]
            destination = output / relative
            if not destination.exists():
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(ROOT / relative, destination)
    write(mapping_path, mapping)
    lock["revision"] = revision
    lock["package"]["version"] = review["version"]
    lock["syncedAt"] = datetime.date.today().isoformat()
    lock["sourceArtifact"] = {"kind": "published-provider-data", **review["publishedPackage"]}
    lock["sourceArtifactManifest"] = f"Fixtures/Catalog/Releases/v{review['version']}.json"
    lock["generatedCatalogSHA256"] = hashlib.sha256(resource.read_bytes()).hexdigest()
    lock["trackedBuiltinProviders"] = sorted({area["providerID"] for area in mapping["areas"] if "providerID" in area})
    paths = set(lock["requiredSourcePaths"])
    for path in review.get("removeSourcePaths", []):
        paths.remove(path)
    for area in mapping["areas"]:
        paths.update(area["upstreamPaths"] + area["upstreamTestPaths"])
    paths.update(str(path.relative_to(upstream)) for path in (upstream / "packages/ai/src").rglob("*.ts"))
    lock["requiredSourcePaths"] = sorted(paths)
    write(output / "Upstream.lock.json", lock)
    live_manifest = output / "Scripts/LiveDifferential/scenarios.json"
    live = json.loads(live_manifest.read_text())
    live["upstreamRevision"] = revision
    write(live_manifest, live)
    for path in (output / "Fixtures").rglob("*.json"):
        if "Catalog" in path.relative_to(output / "Fixtures").parts or path.name == "Manifest.json":
            continue
        def refresh(value):
            if isinstance(value, str):
                return revision if value == review["baseRevision"] else value
            if isinstance(value, list):
                return [refresh(item) for item in value]
            if not isinstance(value, dict):
                return value
            result = {key: refresh(item) for key, item in value.items()}
            for key, item in result.items():
                source = upstream / key
                if key.startswith("packages/") and source.is_file() and isinstance(item, str) and re.fullmatch(r"[0-9a-f]{64}", item):
                    result[key] = hashlib.sha256(source.read_bytes()).hexdigest()
            if isinstance(result.get("path"), str) and result["path"].startswith("packages/") and "sha256" in result:
                result["sha256"] = hashlib.sha256((upstream / result["path"]).read_bytes()).hexdigest()
            return result
        write(path, refresh(json.loads(path.read_text())))
    return output


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--candidate", required=True)
    parser.add_argument("--upstream", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    print(stage(args.output.resolve(), args.upstream.resolve(), args.candidate))
