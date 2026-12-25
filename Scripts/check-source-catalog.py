#!/usr/bin/env python3
"""Verify source-derived catalog provenance and reproduce the complete artifact."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile


def verify(repo, upstream, lock, catalog):
    artifact = lock['sourceArtifact']
    manifest_path = repo / lock['sourceArtifactManifest']
    manifest_bytes = manifest_path.read_bytes()
    evidence = json.loads(manifest_bytes)
    if artifact.get('kind') == 'published-provider-data':
        if (evidence['revision'] != lock['revision'] or evidence['repository'] != lock['repository']
                or evidence['version'] != lock['package']['version']
                or artifact != {'kind': 'published-provider-data', **evidence['publishedPackage']}
                or catalog.get('sourceArtifact') != artifact or 'publishedArtifact' in catalog):
            raise ValueError('Published catalog source identity differs from lock')
        with tempfile.TemporaryDirectory(prefix='verify-release-catalog-') as temporary:
            output = Path(temporary) / 'catalog.json'
            subprocess.run(['python3', str(repo / 'Scripts/replay-release-catalog.py'),
                            '--upstream', str(upstream), '--manifest', str(manifest_path),
                            '--output', str(output)], check=True)
            if hashlib.sha256(output.read_bytes()).hexdigest() != lock['generatedCatalogSHA256'] or json.loads(output.read_bytes()) != catalog:
                raise ValueError('Bundled release catalog differs from exact-source replay')
        ultra = repo / "Sources/PiAIProviderRuntime/Resources/GoogleAIUltra.json"
        source = upstream / "packages/ai/src/providers/data/google-ai-ultra.json"
        if source.exists() or ultra.exists():
            models = list(json.loads(source.read_bytes())["google-interactions"].values())
            expected = dict(id="google-ai-ultra", name="Google AI Ultra plan", baseURL=models[0]["baseUrl"],
                            headers={}, authorizationMethods=["oauth"], models=models)
            if json.loads(ultra.read_bytes()) != expected:
                raise ValueError("Optional Google AI Ultra catalog differs from pinned source")
        return
    if evidence['candidate'] != lock['revision'] or evidence['repository'] != lock['repository'] or evidence['package'] != lock['package']:
        raise ValueError('Source catalog evidence identity differs from upstream lock')
    expected = {
        'kind': 'frozen-public-catalog-inputs',
        'evidenceSHA256': hashlib.sha256(manifest_bytes).hexdigest(),
        'responseArchiveSHA256': evidence['responseArchive']['sha256'],
    }
    if artifact != expected or catalog.get('sourceArtifact') != expected:
        raise ValueError('Source catalog provenance differs from frozen evidence')
    if 'publishedArtifact' in lock or 'publishedArtifact' in catalog:
        raise ValueError('Source-derived catalog must not claim npm provenance')
    with tempfile.TemporaryDirectory(prefix='verify-source-catalog-') as temporary:
        output = Path(temporary) / 'catalog.json'
        subprocess.run(['python3', str(repo / 'Scripts/replay-schema6-catalog.py'),
                        '--upstream', str(upstream), '--manifest', str(manifest_path),
                        '--output', str(output)], check=True)
        if json.loads(output.read_bytes()) != catalog:
            raise ValueError('Bundled catalog differs from source replay')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', type=Path, required=True)
    parser.add_argument('--upstream', type=Path, required=True)
    args = parser.parse_args()
    verify(args.repo, args.upstream,
           json.loads((args.repo / 'Upstream.lock.json').read_bytes()),
           json.loads((args.repo / 'Sources/PiAIProviderRuntime/Resources/BuiltinCatalog.json').read_bytes()))
