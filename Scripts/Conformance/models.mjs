export * from "pi-conformance:upstream-models";
export { getModel, getModels, getProviders } from "./bridge.mjs";
export { getSupportedThinkingLevels, clampThinkingLevel, calculateCost } from "./helpers.mjs";

import { createProvider as createSourceProvider } from "pi-conformance:upstream-models";
import { invokeNative, recordNative } from "./bridge.mjs";

export function createProvider(input) {
  const source = createSourceProvider(input);
  const entries = map => Object.fromEntries(Object.entries(map ?? {}).map(([key, value]) => [key, value !== undefined]));
  const single = typeof input.api?.stream === "function";
  const maps = {chat: entries(single ? {} : input.api), images: entries(input.images), classifiers: entries(input.classifiers)};
  const keys = Object.fromEntries(Object.entries(maps).map(([key, value]) => [key, Object.keys(value)]));
  const models = input.models.map(({type, api}) => ({type, api}));
  return new Proxy(source, { get(target, name) {
    if (name === "getDefaultModelId" && input.getDefaultModelId) return () => {
      const result = invokeNative({operation:"catalog.default", provider:input.id, defaultModelId:input.getDefaultModelId()});
      recordNative("catalog.default", "*", result?.failure);
      return result ?? undefined;
    };
    if (["chatApis", "imageApis", "classifierApis"].includes(name)) {
      const result = invokeNative({operation:"catalog.implementations", single, models, keys, ...maps});
      recordNative("catalog.implementations", "*", result?.failure);
      return result[name];
    }
    return Reflect.get(target, name);
  }});
}
