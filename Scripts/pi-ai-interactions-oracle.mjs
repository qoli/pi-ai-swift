import {readFileSync} from "node:fs";
import {execFileSync} from "node:child_process";
import {pathToFileURL} from "node:url";
import path from "node:path";
import {providerContextAdapter} from "./pi-ai-provider-context.mjs";

const [root, fixturePath] = process.argv.slice(2);
const fixture = JSON.parse(readFileSync(fixturePath, "utf8"));
const revision = execFileSync("git", ["-C", root, "rev-parse", "HEAD"], {encoding:"utf8"}).trim();
if (fixture.upstreamRevision !== revision) throw new Error("Interactions source mismatch");
const source = file => import(pathToFileURL(path.join(root, "packages/ai/src", file)));
const {stream} = await source("api/google-interactions.ts");
const {GOOGLE_AI_ULTRA_MODELS} = await source("providers/google-ai-ultra.models.ts");
const normalize = await providerContextAdapter(root);
const cases = {};
for (const spec of fixture.cases) {
  const captured = {};
  const context = normalize({systemPrompt:fixture.system, messages:[{role:"user", content:fixture.user, timestamp:0}]});
  const result = await stream(GOOGLE_AI_ULTRA_MODELS[fixture.model], context, {
    headers:{Authorization:"Bearer fixture"}, maxRetries:0, maxTokens:128, thinkingLevel:"low",
    fetch: async (url, init) => {
      captured.url = String(url);
      captured.payload = JSON.parse(init.body);
      return new Response(spec.body, {status:spec.status, headers:{"Content-Type":"text/event-stream"}});
    }
  }).result();
  cases[spec.id] = {...captured, stop:result.stopReason, rawStop:result.rawStopReason, error:result.errorMessage,
    responseID:result.responseId, content:result.content, tokens:result.usage.totalTokens};
}
console.log(JSON.stringify({upstreamRevision:revision, cases}));
