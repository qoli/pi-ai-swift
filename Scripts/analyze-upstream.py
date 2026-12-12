#!/usr/bin/env python3
"""Report the impact of an exact upstream Git candidate without checking it out."""
import argparse
import json
from pathlib import Path
import re
import subprocess


ROOT = Path(__file__).resolve().parents[1]


def git(upstream, *args):
    return subprocess.check_output(["git", "--no-lazy-fetch", "-C", str(upstream), *args])


def commit(upstream, revision):
    if not re.fullmatch("[0-9a-f]{40}", revision):
        raise ValueError("Expected a full lowercase commit SHA")
    if git(upstream, "cat-file", "-t", revision).strip() != b"commit":
        raise ValueError(f"Expected a commit object for {revision}")
    return revision


def changes(raw, tracked):
    fields = iter(raw.decode().split("\0")[:-1])
    return {path: status for status, path in zip(fields, fields, strict=True)
            if path in tracked or path.startswith(("packages/ai/", "packages/schema/", "packages/telemetry/"))}


def inventory(factories, types):
    imports = dict(re.findall(r'import\s*\{\s*(\w+Provider)\s*\}\s*from\s*"\./([^"]+)\.ts"', factories))
    body = re.search(r'export function builtinProviders\(\)[^{]*\{\s*return\s*\[(.*?)\];', factories, re.S)
    entries = [part.strip() for part in body[1].strip().rstrip(",").split(",")] if body else []
    if not entries or any(not item.endswith("()") or item[:-2] not in imports for item in entries):
        raise ValueError("Review the upstream builtinProviders factory syntax")
    result = {"providers": {imports[item[:-2]] for item in entries}}
    for name in ("KnownApi", "KnownImageApi", "KnownClassifierApi"):
        field = re.search(rf'export type {name}\s*=\s*([^;]+);', types)
        if not field or not re.fullmatch(r'\|?\s*"[^"]+"(?:\s*\|\s*"[^"]+")*\s*', field[1]):
            raise ValueError(f"Review the upstream {name} declaration")
        result[name] = set(re.findall(r'"([^"]+)"', field[1]))
    return result


def impact(areas, files):
    owners = {area["id"]: sorted(files.keys() & set(area["upstreamPaths"] + area["upstreamTestPaths"]))
              for area in areas}
    affected = {key for key, paths in owners.items() if paths}
    while True:
        consumers = {area["id"] for area in areas if affected.intersection(area["dependsOn"])}
        if consumers <= affected:
            break
        affected.update(consumers)
    result = {}
    for area in areas:
        key = area["id"]
        if key in affected:
            result[key] = {
                "changedPaths": owners[key],
                "affectedDependencies": sorted(affected.intersection(area["dependsOn"])),
                **{field: area[field] for field in ("swiftPaths", "plannedSwiftPaths", "upstreamTestPaths",
                                                   "evidence", "requiredGates")},
            }
    mapped = {path for paths in owners.values() for path in paths}
    return {"affectedAreas": result, "unmappedPaths": sorted(files.keys() - mapped)}


def analyze(upstream, lock, mapping, candidate):
    base = commit(upstream, lock["revision"])
    target = commit(upstream, candidate)
    raw = git(upstream, "diff", "--no-ext-diff", "--no-renames", "--name-status", "-z", base, target, "--")
    files = changes(raw, set(lock["requiredSourcePaths"]))

    def read_inventory(revision):
        return inventory(*(git(upstream, "show", f"{revision}:packages/ai/src/{name}").decode()
                           for name in ("providers/all.ts", "types.ts")))

    before, after = read_inventory(base), read_inventory(target)
    return {
        "baseRevision": base, "candidateRevision": target,
        "scope": "Git sources and accepted mappings. Review ownership and release catalog separately.",
        "inventory": {key: {"added": sorted(after[key] - value), "removed": sorted(value - after[key])}
                      for key, value in before.items()},
        "changedPaths": files,
        "changedSuites": {path: status for path, status in files.items()
                          if path.startswith("packages/ai/test/") and path.endswith(".test.ts")},
        "catalogChanges": sorted(path for path in files if path.startswith("packages/ai/catalog/")),
        **impact(mapping["areas"], files),
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--candidate", required=True, help="Full commit SHA already fetched into the upstream repository")
    parser.add_argument("--upstream", type=Path, default=ROOT / ".build/upstreams/pi")
    args = parser.parse_args()
    try:
        report = analyze(args.upstream, json.loads((ROOT / "Upstream.lock.json").read_text()),
                         json.loads((ROOT / "UpstreamMappings/pi-ai.json").read_text()), args.candidate)
    except (ValueError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
    print(json.dumps(report, indent=2, sort_keys=True))
