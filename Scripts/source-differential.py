#!/usr/bin/env python3

import argparse
import json
import pathlib
import subprocess
import sys


def canonical(document: object) -> str:
    return json.dumps(document, indent=2, sort_keys=True, ensure_ascii=False) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo", type=pathlib.Path, required=True)
    parser.add_argument("--upstream", type=pathlib.Path, required=True)
    parser.add_argument("--generate", action="store_true")
    arguments = parser.parse_args()

    repo = arguments.repo.resolve()
    upstream = arguments.upstream.resolve()
    lock = json.loads((repo / "Upstream.lock.json").read_text(encoding="utf-8"))
    revision = subprocess.run(
        ["git", "-C", str(upstream), "rev-parse", "HEAD"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()
    if revision != lock["revision"]:
        raise SystemExit(
            f"source oracle revision mismatch: expected {lock['revision']}, found {revision}"
        )

    request_case_path = repo / "Fixtures/Differential/Cases/request-rich.json"
    verify_or_generate(
        repo=repo,
        revision=revision,
        repository=lock["repository"],
        script="pi-ai-source-oracle.mjs",
        arguments=[str(upstream), str(request_case_path)],
        output_path=repo / "Fixtures/Differential/Oracle/request-rich.json",
        generate=arguments.generate,
        description="request",
    )
    verify_or_generate(
        repo=repo,
        revision=revision,
        repository=lock["repository"],
        script="pi-ai-replay-oracle.mjs",
        arguments=[
            str(upstream),
            str(repo / "Fixtures/Differential/Cases/request-replay.json"),
            str(request_case_path),
        ],
        output_path=repo / "Fixtures/Differential/Oracle/request-replay.json",
        generate=arguments.generate,
        description="request replay",
    )
    verify_or_generate(
        repo=repo,
        revision=revision,
        repository=lock["repository"],
        script="pi-ai-secondary-request-oracle.mjs",
        arguments=[
            str(upstream),
            str(repo / "Fixtures/Differential/Cases/request-secondary.json"),
        ],
        output_path=repo / "Fixtures/Differential/Oracle/request-secondary.json",
        generate=arguments.generate,
        description="secondary request",
    )
    verify_or_generate_exact(
        repo=repo,
        script="pi-ai-request-domain-oracle.mjs",
        arguments=[
            str(upstream),
            str(repo / "Fixtures/Differential/Cases/request-domain.json"),
        ],
        output_path=repo / "Fixtures/Differential/Oracle/request-domain.json",
        generate=arguments.generate,
        description="request-domain contract",
    )
    verify_or_generate_exact(
        repo=repo,
        script="pi-ai-provider-options-oracle.mjs",
        arguments=[
            str(upstream),
            str(repo / "Fixtures/Differential/Cases/provider-options.json"),
        ],
        output_path=repo / "Fixtures/Differential/Oracle/provider-options.json",
        generate=arguments.generate,
        description="provider option and session-header contract",
    )
    for script, case_relative, oracle_relative, description in [
        (
            "pi-ai-strict-fallback-oracle.mjs",
            "Fixtures/Differential/Cases/strict-fallback-inline.json",
            "Fixtures/Differential/Oracle/strict-fallback-inline.json",
            "Anthropic inline tool values and strict fallback",
        ),
        (
            "pi-ai-bedrock-input-interop-oracle.mjs",
            "Fixtures/Differential/Cases/bedrock-input-interop.json",
            "Fixtures/Differential/Oracle/bedrock-input-interop.json",
            "Bedrock unknown content and raw UTF-16",
        ),
        (
            "pi-ai-client-identity-oracle.mjs",
            "Fixtures/Differential/Cases/client-identity.json",
            "Fixtures/Differential/Oracle/client-identity.json",
            "client identity and attribution headers",
        ),
        (
            "pi-ai-anthropic-bedrock-request-oracle.mjs",
            "Fixtures/Differential/Cases/request-anthropic-bedrock.json",
            "Fixtures/Differential/Oracle/request-anthropic-bedrock.json",
            "Anthropic and Bedrock request branches",
        ),
        (
            "pi-ai-google-request-oracle.mjs",
            "Fixtures/Differential/Cases/request-google-branches.json",
            "Fixtures/Differential/Oracle/request-google-branches.json",
            "Google request branches",
        ),
        (
            "openai-request-branch-oracle.mjs",
            "Fixtures/OpenAIRequestBranches/Cases/request-branches.json",
            "Fixtures/OpenAIRequestBranches/Oracle/request-branches.json",
            "OpenAI request branches",
        ),
        (
            "pi-ai-azure-configuration-oracle.mjs",
            "Fixtures/AzureOpenAIConfiguration/Cases/configuration.json",
            "Fixtures/AzureOpenAIConfiguration/Oracle/configuration.json",
            "Azure OpenAI configuration branches",
        ),
        (
            "openai-request-branch-oracle.mjs",
            "Fixtures/OpenAIRequestBranches/Cases/completions-compat.json",
            "Fixtures/OpenAIRequestBranches/Oracle/completions-compat.json",
            "detected Completions compatibility",
        ),
        (
            "openai-request-branch-oracle.mjs",
            "Fixtures/OpenAIRequestBranches/Cases/mistral-request-options.json",
            "Fixtures/OpenAIRequestBranches/Oracle/mistral-request-options.json",
            "raw and logical Mistral request controls",
        ),
    ]:
        verify_or_generate_exact(
            repo=repo,
            script=script,
            arguments=[str(upstream), str(repo / case_relative)],
            output_path=repo / oracle_relative,
            generate=arguments.generate,
            description=description,
        )
    verify_or_generate(
        repo=repo,
        revision=revision,
        repository=lock["repository"],
        script="pi-ai-response-oracle.mjs",
        arguments=[
            str(upstream),
            str(repo / "Fixtures/Differential/Cases/response-rich.json"),
        ],
        output_path=repo / "Fixtures/Differential/Oracle/response-rich.json",
        generate=arguments.generate,
        description="response event",
    )
    for script, case_relative, oracle_relative, description in [
        (
            "pi-ai-anthropic-bedrock-pi-response-oracle.mjs",
            "Fixtures/Differential/Cases/response-anthropic-bedrock-pi.json",
            "Fixtures/Differential/Oracle/response-anthropic-bedrock-pi.json",
            "Anthropic Bedrock and Pi response branches",
        ),
        (
            "pi-ai-provider-response-branches-oracle.mjs",
            "Fixtures/Differential/Cases/response-provider-branches.json",
            "Fixtures/Differential/Oracle/response-provider-branches.json",
            "Google Mistral and OpenRouter response branches",
        ),
        (
            "openai-response-event-oracle.mjs",
            "Fixtures/OpenAIRequestBranches/Cases/response-event-branches.json",
            "Fixtures/OpenAIRequestBranches/Oracle/response-event-branches.json",
            "OpenAI response branches",
        ),
    ]:
        verify_or_generate_exact(
            repo=repo,
            script=script,
            arguments=[str(upstream), str(repo / case_relative)],
            output_path=repo / oracle_relative,
            generate=arguments.generate,
            description=description,
        )
    for failure_name, description in [
        ("failure-http", "HTTP failure"),
        ("failure-malformed-wire", "malformed-wire failure"),
        ("failure-missing-terminal", "missing-terminal failure"),
        ("failure-provider-declared", "provider-declared failure"),
        ("failure-cancellation", "cancellation failure"),
    ]:
        verify_or_generate(
            repo=repo,
            revision=revision,
            repository=lock["repository"],
            script="pi-ai-failure-oracle.mjs",
            arguments=[
                str(upstream),
                str(repo / f"Fixtures/Differential/Cases/{failure_name}.json"),
                str(request_case_path),
            ],
            output_path=repo / f"Fixtures/Differential/Oracle/{failure_name}.json",
            generate=arguments.generate,
            description=description,
        )
    if lock['schemaVersion'] == 4:
        for script, cases, output, description in [
            ('pi-ai-custom-endpoint-oracle.mjs', 'Fixtures/Differential/Cases/custom-provider-endpoints.json',
             'Fixtures/Differential/Oracle/custom-provider-endpoints.json', 'custom provider endpoint URLs'),
            ('pi-ai-radius-catalog-oracle.mjs',
             'Fixtures/Differential/Cases/radius-catalog.json',
             'Fixtures/Differential/Oracle/radius-catalog.json', 'Radius baseline and dynamic catalog replacement'),
            ('pi-ai-auth-resolution-oracle.mjs',
             'Fixtures/Differential/Cases/auth-resolution.json',
             'Fixtures/Differential/Oracle/auth-resolution.json', 'provider authentication selection, overlays and error stages'),
            ('pi-ai-oauth-refresh-lifecycle-oracle.mjs',
             'Fixtures/Differential/Cases/oauth-refresh-lifecycle.json',
             'Fixtures/Differential/Oracle/oauth-refresh-lifecycle.json', 'OAuth refresh locking, cancellation and failure lifecycle'),
            ('pi-ai-oauth-metadata-oracle.mjs',
             'Fixtures/Differential/Cases/oauth-metadata.json',
             'Fixtures/Differential/Oracle/oauth-metadata.json', 'built-in OAuth catalog metadata'),
            ('pi-ai-credential-store-oracle.mjs',
             'Fixtures/Differential/Cases/credential-store.json',
             'Fixtures/Differential/Oracle/credential-store.json', 'credential store mutation and cancellation contract'),
            ('pi-ai-oauth-resolution-oracle.mjs',
             'Fixtures/Differential/Cases/oauth-resolution.json',
             'Fixtures/Differential/Oracle/oauth-resolution.json', 'stored OAuth default validity and refresh acceptance'),
            ('pi-ai-openrouter-personalization-oracle.mjs',
             'Fixtures/Differential/Cases/openrouter-personalization.json',
             'Fixtures/Differential/Oracle/openrouter-personalization.json', 'OpenRouter key-specific catalog personalization'),
            ('pi-ai-output-budget-oracle.mjs',
             'Fixtures/Differential/Cases/output-budget.json',
             'Fixtures/Differential/Oracle/output-budget.json', 'provider dynamic output budget'),
            ('pi-ai-context-overflow-oracle.mjs',
             'Fixtures/Differential/Cases/context-overflow.json',
             'Fixtures/Differential/Oracle/context-overflow.json', 'provider context overflow classification'),
            ('pi-ai-environment-keys-oracle.mjs',
             'Fixtures/Differential/Cases/environment-keys.json',
             'Fixtures/Differential/Oracle/environment-keys.json', 'environment API key discovery'),
            ('pi-ai-reasoning-selection-oracle.mjs',
             'Fixtures/Differential/Cases/reasoning-selection.json',
             'Fixtures/Differential/Oracle/reasoning-selection.json', 'explicit caller reasoning selection'),
            ('pi-ai-primary-authorization-oracle.mjs',
             'Fixtures/Differential/Cases/primary-authorization.json',
             'Fixtures/Differential/Oracle/primary-authorization.json', 'primary auth context and login choices'),
            ('pi-ai-provider-adaptation-oracle.mjs',
             'Fixtures/Differential/Cases/provider-adaptation.json',
             'Fixtures/Differential/Oracle/provider-adaptation.json', 'classifier and subscription authorization adaptations'),
            ('pi-ai-cloud-authorization-oracle.mjs',
             'Fixtures/Differential/Cases/cloud-authorization.json',
             'Fixtures/Differential/Oracle/cloud-authorization.json', 'cloud primary authorization selection'),
            ('pi-ai-streaming-json-oracle.mjs',
             'Fixtures/Differential/Cases/streaming-json.json',
             'Fixtures/Differential/Oracle/streaming-json.json', 'incremental JSON changes and immutable snapshots'),
            ('pi-ai-provider-errors-oracle.mjs',
             'Fixtures/Differential/Cases/provider-errors.json',
             'Fixtures/Differential/Oracle/provider-errors.json', 'provider error shape priorities'),
            ('pi-ai-codex-transport-oracle.mjs',
             'Fixtures/Differential/Cases/codex-transport.json',
             'Fixtures/Differential/Oracle/codex-transport.json', 'Codex transport edge projection'),
            ('pi-ai-bedrock-region-oracle.mjs',
             'Fixtures/Differential/Cases/bedrock-signing-region.json',
             'Fixtures/Differential/Oracle/bedrock-signing-region.json', 'Bedrock signing region priority'),
            ('pi-ai-auth-url-oracle.mjs',
             'Fixtures/Differential/Cases/auth-verification-urls.json',
             'Fixtures/Differential/Oracle/auth-verification-urls.json', 'OAuth verification URL acceptance'),
            ('pi-ai-interactions-oracle.mjs', 'Fixtures/Differential/Cases/google-interactions.json', 'Fixtures/Differential/Oracle/google-interactions.json', 'Google AI Ultra interactions'),
            ('pi-ai-provider-intent-oracle.mjs',
             'Fixtures/Differential/Cases/provider-intent.json',
             'Fixtures/Differential/Oracle/provider-intent.json', 'provider-owned October request intent'),
            ('pi-ai-strict-fallback-oracle.mjs',
             'Fixtures/Differential/Cases/strict-fallback.json',
             'Fixtures/Differential/Oracle/strict-fallback.json', 'preferred strict retry boundaries'),
            ('pi-ai-tool-arguments-oracle.mjs',
             'Fixtures/Differential/Cases/tool-arguments.json',
             'Fixtures/Differential/Oracle/tool-arguments.json', 'completed tool argument acceptance'),
            ('pi-ai-image-retry-oracle.mjs',
             'Fixtures/Differential/Cases/image-request-retry.json',
             'Fixtures/Differential/Oracle/image-request-retry.json', 'image request retry defaults and explicit zero'),
            ('google-response-identity-oracle.mjs', None,
             'Fixtures/GoogleResponseIdentity/identity.json', 'Google emission identity lifecycle'),
            ('candidate-completions-oracle.mjs', None,
             'Fixtures/CandidateCompletions/request.json', 'completion strict and empty-text cases'),
            ('pi-ai-anthropic-candidate-usage-oracle.mjs',
             'Fixtures/Differential/Cases/anthropic-candidate-cache-ttl.json',
             'Fixtures/Differential/Oracle/anthropic-candidate-cache-ttl.json', 'Anthropic delta cache TTL'),
            ('pi-ai-cloudflare-auth-oracle.mjs',
             'Fixtures/Differential/Cases/cloudflare-auth.json',
             'Fixtures/Differential/Oracle/cloudflare-auth.json', 'Cloudflare stored credential and request authentication'),
            ('pi-ai-mistral-http-oracle.mjs',
             'Fixtures/Differential/Cases/mistral-http.json',
             'Fixtures/Differential/Oracle/mistral-http.json', 'Mistral HTTP headers and error presentation'),
            ('pi-ai-mistral-timeout-oracle.mjs',
             'Fixtures/Differential/Cases/mistral-timeout.json',
             'Fixtures/Differential/Oracle/mistral-timeout.json', 'Mistral header timeout lifecycle'),
            ('pi-ai-candidate-headers-oracle.mjs',
             'Fixtures/Differential/Cases/candidate-provider-headers.json',
             'Fixtures/Differential/Oracle/candidate-provider-headers.json', 'case-insensitive headers'),
        ]:
            verify_or_generate_exact(
                repo=repo, script=script,
                arguments=[str(upstream)] + ([str(repo / cases)] if cases else []),
                output_path=repo / output, generate=arguments.generate,
                description=description,
            )
    return 0


def verify_or_generate(
    *,
    repo: pathlib.Path,
    revision: str,
    repository: str,
    script: str,
    arguments: list[str],
    output_path: pathlib.Path,
    generate: bool,
    description: str,
) -> None:
    process = subprocess.run(
        [
            "node",
            str(repo / "Scripts" / script),
            *arguments,
        ],
        check=False,
        capture_output=True,
        text=True,
        timeout=60,
    )
    if process.returncode != 0:
        raise SystemExit(
            "source oracle execution failed:\n" + process.stderr.strip()
        )
    observed = json.loads(process.stdout)
    observed["upstreamRepository"] = repository
    observed["upstreamRevision"] = revision
    rendered = canonical(observed)

    if generate:
        output_path.parent.mkdir(parents=True, exist_ok=True)
        output_path.write_text(rendered, encoding="utf-8")
        print(f"generated {output_path}")
        return

    if not output_path.is_file():
        raise SystemExit(f"missing source-derived oracle: {output_path}")
    expected = output_path.read_text(encoding="utf-8")
    if expected != rendered:
        raise SystemExit(
            f"source-derived {description} oracle drift; regenerate explicitly and review the semantic diff"
        )
    protocol_count = len(observed.get("protocols", {}))
    suffix = f" for {protocol_count} protocols" if protocol_count else ""
    print(f"verified source-derived {description} oracle{suffix}")


def verify_or_generate_exact(
    *,
    repo: pathlib.Path,
    script: str,
    arguments: list[str],
    output_path: pathlib.Path,
    generate: bool,
    description: str,
) -> None:
    process = subprocess.run(
        ["node", str(repo / "Scripts" / script), *arguments],
        check=False,
        capture_output=True,
        text=True,
        timeout=60,
    )
    if process.returncode != 0:
        raise SystemExit(
            f"source oracle execution failed for {description}:\n"
            + process.stderr.strip()
        )
    rendered = canonical(json.loads(process.stdout))
    if generate:
        output_path.parent.mkdir(parents=True, exist_ok=True)
        output_path.write_text(rendered, encoding="utf-8")
        print(f"generated {output_path}")
        return
    if not output_path.is_file() or output_path.read_text(encoding="utf-8") != rendered:
        raise SystemExit(
            f"source-derived {description} oracle drift; regenerate explicitly and review the semantic diff"
        )
    print(f"verified source-derived {description} oracle")


if __name__ == "__main__":
    sys.exit(main())
