import { invokeNative, recordNative } from "./native-operations.mjs";

function budget(operation, context, options) {
  const messages = Array.isArray(context) ? context : context.messages;
  const result = invokeNative({ operation, messages, ...options });
  recordNative(operation, "*", result?.failure);
  if (result?.failure) throw new Error(result.failure.message);
  return result;
}

export function clampMaxTokensToContext(model, context, maximum) {
  return budget("budget.clampMaxTokensToContext", context, { window: model.contextWindow, maximum });
}

export function estimateContextTokens(context) {
  return budget("budget.estimateContextTokens", context);
}
