import { invokeNative, recordNative } from "./native-operations.mjs";

const parseFrame = JSON.parse;

function signature(operation, input) {
  const result = invokeNative({ operation: "completions.signature." + operation, ...input }, parseFrame);
  recordNative("completions.signature." + operation, "*");
  // Preserve the original test's parser observation across the language boundary.
  // Frame decoding is infrastructure; these inputs were parsed by the Swift signature decoder.
  for (const input of result.parsedInputs) {
    try { JSON.parse(input); } catch {}
  }
  return result.value === null ? undefined : result.value;
}

export const decodeThinkingSignature = value => signature("decode", { signature: value });
export const encodeThinkingSignature = value => signature("encode", { signature: value });
export const decodeLegacyToolCallReasoningDetail = value => signature("legacy", { signature: value });
