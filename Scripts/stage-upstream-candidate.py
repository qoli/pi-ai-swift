#!/usr/bin/env python3
"""Prepare a disposable acceptance package without changing the accepted checkout's lock."""
import argparse
import copy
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
from candidate import inventory, profile


def write(path, data):
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n")


def stage(output, upstream, revision):
    lock = json.loads((ROOT / "Upstream.lock.json").read_text())
    review = profile(ROOT, revision, lock["revision"])
    actual = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=upstream, text=True).strip()
    if actual != revision or subprocess.check_output(["git", "status", "--porcelain"], cwd=upstream):
        raise ValueError("Acceptance staging requires the clean exact candidate checkout")
    output.mkdir(parents=True)
    for name in ["Package.swift", "Package.resolved", "AGENTS.md", "LICENSE", "NOTICE", "Upstream.lock.json"]:
        shutil.copyfile(ROOT / name, output / name)
    for name in ["Sources", "Tests", "Scripts", "Fixtures", "UpstreamMappings"]:
        shutil.copytree(ROOT / name, output / name, ignore=shutil.ignore_patterns("__pycache__"))
    resource = output / "Sources/PiAIProviderRuntime/Resources/BuiltinCatalog.json"
    subprocess.run(["node", str(ROOT / "Scripts/generate-source-catalog.mjs"), str(upstream),
                    str(ROOT / f"Scripts/Conformance/candidate-v{review['version']}.json"), str(resource)], check=True)
    manifest = json.loads((ROOT / "Scripts/Conformance/suites.json").read_text())
    write(output / "Scripts/Conformance/suites.json", inventory(upstream, manifest, review))
    audit = json.loads((ROOT / "Scripts/Conformance/scope-audit.json").read_text())
    audit["upstreamRevision"] = revision
    audit["cases"].extend(review.get("scopeCaseAdditions", []))
    for case in audit["cases"]:
        case["testSHA256"] = hashlib.sha256((upstream / case["upstreamTest"]).read_bytes()).hexdigest()
        for ref in case["references"]:
            ref["sha256"] = hashlib.sha256((upstream / ref["path"]).read_bytes()).hexdigest()
    write(output / "Scripts/Conformance/scope-audit.json", audit)
    mapping_path = output / "UpstreamMappings/pi-ai.json"
    mapping = json.loads(mapping_path.read_text())
    old_path = "Sources/PiAIProviderRuntime/Wire/OpenRouterImages/OpenRouterImagesAdapter.swift"
    new_path = "Sources/PiAIProviderRuntime/Wire/OpenRouterImages/ProviderImagesAdapter.swift"
    for area in mapping["areas"]:
        area["swiftPaths"] = [new_path if path == old_path else path for path in area["swiftPaths"]]
        area["dependsOn"] = ["wire-openrouter-chat-images" if x == "wire-openrouter-images" else x
                             for x in area["dependsOn"]]
    images = next(area for area in mapping["areas"] if area["id"] == "wire-openrouter-images")
    images["id"] = "wire-openrouter-chat-images"
    images["protocolID"] = "openrouter-chat-images"
    images["upstreamPaths"] = [path.replace("openrouter-images.ts", "openrouter-chat-images.ts")
                              .replace("openrouter-images.lazy.ts", "openrouter-chat-images.lazy.ts")
                              for path in images["upstreamPaths"]]
    images["upstreamTestPaths"].append("packages/ai/test/openrouter-chat-images.test.ts")
    for api, provider in [("openrouter-images", "openrouter"), ("pi-image", "radius")]:
        area = copy.deepcopy(images)
        area.update({"id": "wire-" + api, "protocolID": api, "imageProviderID": provider,
                     "responsibility": f"Exact {api} image request, response, usage, errors and cancellation."})
        area["upstreamPaths"] = [f"packages/ai/src/api/{api}.ts", f"packages/ai/src/api/{api}.lazy.ts",
                                 "packages/ai/src/api/json-request.ts"]
        area["upstreamTestPaths"] = [f"packages/ai/test/{api}.test.ts", "packages/ai/test/fetch-option.test.ts"]
        mapping["areas"].append(area)
    for area in mapping["areas"]:
        if area["id"].startswith("wire-") and area.get("protocolID") in {
            "openrouter-chat-images", "openrouter-images", "pi-image"
        }:
            if area["protocolID"].startswith("openrouter-"):
                area["upstreamPaths"].append("packages/ai/src/api/openrouter-images-shared.ts")
            area["swiftPaths"] = [new_path, "Sources/PiAIProviderRuntime/Wire/Common/ProviderJSONRequest.swift",
                                  "Sources/PiAIProviderRuntime/Wire/Common/ProviderPiUsage.swift"]
            area["evidence"] += ["Tests/PiAIProviderRuntimeTests/ImageRequestRetryTests.swift#imageRetryDefaultsAndExplicitZeroMatchPinnedSource",
                                 "Tests/PiAIProviderRuntimeTests/ImageRequestRetryFixtures.swift",
                                 "Scripts/pi-ai-image-retry-oracle.mjs",
                                 "Fixtures/Differential/Cases/image-request-retry.json",
                                 "Fixtures/Differential/Oracle/image-request-retry.json"]
        if area["id"] == "wire-common":
            area["swiftPaths"] += ["Sources/PiAIProviderRuntime/Wire/Common/ProviderJSONRequest.swift",
                                   "Sources/PiAIProviderRuntime/Wire/Common/ProviderPiUsage.swift"]
        if area["id"] == "wire-openai-completions":
            area["upstreamPaths"].append("packages/ai/src/api/openai-completions-reasoning.ts")
            area["upstreamTestPaths"] += ["packages/ai/test/openai-completions-reasoning.test.ts",
                                          "packages/ai/test/openai-completions-reasoning-opaque.test.ts"]
        if area["id"] == "provider-radius":
            area["upstreamPaths"] += ["packages/ai/src/api/pi-image.ts", "packages/ai/src/api/pi-image.lazy.ts"]
            area["dependsOn"].append("wire-pi-image")
        if area["id"] == "provider-openrouter":
            area["dependsOn"].append("wire-openrouter-images")
        if area["id"] in {"provider-baseten", "provider-opencode-go"}:
            area["dependsOn"].append("provider-typesafe-classifiers")
        if area["id"] == "provider-opencode-go":
            area["verificationBoundary"] = (
                "The request-scoped routing ID for missing sessionId is a local extension. "
                "See Docs/OPENCODE_GO_SESSION_EXTENSION.md for scope and evidence. "
                "The current catalog is projected from the checksum-verified release artifact "
                "at the locked revision. Frozen Schema6 gateway inputs remain historical regression evidence."
            )
        if area["id"] == "unchanged-upstream-conformance":
            area["upstreamTestPaths"] += ["packages/ai/test/" + name for name in review["addSuites"]]
            area["evidence"] += ["Scripts/Conformance/CompletionsReasoningProbe.swift",
                                 "Scripts/Conformance/completions-reasoning.mjs"]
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
    paths = set(lock["requiredSourcePaths"])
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
