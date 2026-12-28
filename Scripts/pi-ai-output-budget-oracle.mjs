import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
import "./pi-ai-source-runtime.mjs";

const [root, input] = process.argv.slice(2);
const fixture = JSON.parse(readFileSync(input, "utf8"));
const upstreamRevision = execFileSync("git", ["-C", root, "rev-parse", "HEAD"], { encoding: "utf8" }).trim();
if (upstreamRevision !== fixture.upstreamRevision) throw new Error("Output budget revision mismatch");
const source = file => import(pathToFileURL(path.join(root, "packages/ai/src", file)));
const { buildBaseOptions } = await source("api/simple-options.ts");
const { estimateContextTokens } = await source("utils/estimate.ts");
const { normalizeContext } = await source("utils/transcript.ts");

function request({ id, previous, characters }) {
  const user = (content, timestamp) => ({ role: "user", content, timestamp });
  const assistant = (totalTokens, timestamp) => ({
    role: "assistant", content: [{ type: "text", text: "kept" }], timestamp,
    usage: { totalTokens, input: totalTokens, output: 0, cacheRead: 0, cacheWrite: 0 },
    stopReason: "stop",
  });
  if (id === "mixed") return normalizeContext({
    systemPrompt: "system", tools: [{ name: "lookup", description: "search", parameters: { type: "object" } }],
    messages: [
      user([{ type: "text", text: "你好 🌍" }, { type: "image" }], 1),
      { ...assistant(0, 2), content: [{ type: "thinking", thinking: "why" }, { type: "text", text: "next" },
        { type: "toolCall", name: "lookup", arguments: { x: 1e-7, url: "a/b" } }] },
      { role: "toolResult", content: [{ type: "text", text: "result" }, { type: "image" }], timestamp: 3 },
    ],
  });
  const messages = [];
  const inserted = ["stale", "newer-usage"].includes(id);
  if (inserted) messages.push(user("summary", 200));
  if (previous !== undefined) {
    const prior = assistant(previous, 100);
    if (id === "cache-sum") prior.usage = { input: previous - 60, output: 10, cacheRead: 20, cacheWrite: 30, totalTokens: 0 };
    if (id === "aborted" || id === "error") prior.stopReason = id;
    messages.push(prior);
  }
  if (id === "newer-usage") messages.push(user("new prompt", 300), assistant(2000, 400));
  if (characters) messages.push(user("x".repeat(characters), 500));
  return normalizeContext({ systemPrompt: id === "stale" ? "system" : undefined, messages });
}

// Stop inside the real provider hook, before transport, to include the
// second context clamp and provider-specific thinking budget projection.
async function thinkingPayload(spec, model, context) {
  const bedrock = spec.api === "bedrock-converse-stream";
  const { streamSimple } = await source("api/" + spec.api + ".ts");
  const providerModel = {
    ...model, reasoning: true, name: spec.model, id: spec.model, api: spec.api,
    provider: bedrock ? "amazon-bedrock" : "anthropic", baseUrl: "https://example.invalid",
    input: ["text"], cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
  };
  let captured;
  const stream = streamSimple(providerModel, context, {
    maxTokens: spec.requested, reasoning: "high", apiKey: "fixture", maxRetries: 0,
    thinkingBudgets: spec.thinking === undefined ? undefined : { high: spec.thinking },
    env: { AWS_REGION: "us-east-1", AWS_BEARER_TOKEN_BEDROCK: "fixture" },
    onPayload(payload) {
      captured = {
        maximum: bedrock ? payload.inferenceConfig.maxTokens : payload.max_tokens,
        thinking: (bedrock ? payload.additionalModelRequestFields : payload).thinking.budget_tokens,
      };
      throw new Error("fixture captured");
    },
  });
  await stream.result();
  if (!captured) throw new Error("No upstream payload for " + spec.id);
  return captured;
}

const cases = [];
for (const spec of fixture.cases) {
  const model = { contextWindow: spec.window, maxTokens: spec.maximum, reasoning: false };
  const context = request(spec);
  const output = spec.api
    ? await thinkingPayload(spec, model, context)
    : { maximum: buildBaseOptions(model, context, { maxTokens: spec.requested }).maxTokens };
  cases.push({ id: spec.id, ...estimateContextTokens(context), ...output });
}
console.log(JSON.stringify({ upstreamRevision, cases }));
