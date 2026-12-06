import {readFileSync} from "node:fs";
import {execFileSync} from "node:child_process";
import {pathToFileURL} from "node:url";
import path from "node:path";
import "./pi-ai-source-runtime.mjs";

const [root, input] = process.argv.slice(2);
const fixture = JSON.parse(readFileSync(input, "utf8"));
const revision = execFileSync("git", ["-C", root, "rev-parse", "HEAD"], {encoding:"utf8"}).trim();
if (revision !== fixture.upstreamRevision) throw new Error("Image retry oracle revision mismatch");
const cases = [];
for (const spec of fixture.cases) {
  const {generateImages} = await import(pathToFileURL(path.join(root, `packages/ai/src/api/${spec.protocolID}.ts`)));
  let requests = 0;
  const result = await generateImages({id:"fixture", name:"Fixture", api:spec.protocolID, provider:"fixture",
    baseUrl:"https://fixture.invalid/v1", input:["text"], output:["image"],
    cost:{input:0,output:0,cacheRead:0,cacheWrite:0}}, {input:[{type:"text",text:"synthetic"}]}, {
    apiKey:"fixture", ...(spec.maximumRetries === null ? {} : {maxRetries:spec.maximumRetries}),
    fetch:async () => {
      requests++;
      return new Response(JSON.stringify(requests < 3 ? {error:{message:"synthetic failure"}} : {
        output:[], data:[{b64_json:"AAAA",media_type:"image/png"}],
        choices:[{finish_reason:"stop",message:{images:[]}}]}), {status:requests < 3 ? 503 : 200});
    },
  });
  cases.push({...spec, requests, stopReason:result.stopReason});
}
console.log(JSON.stringify({upstreamRevision:revision, cases}, null, 2));
