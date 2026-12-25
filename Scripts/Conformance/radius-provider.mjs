import { invokeNative, recordNative } from "./native-operations.mjs";
import { resolveRadiusCatalog } from "./authorization.mjs";

export function nativeRadiusProvider(provider, options = {}) {
  let state, recommendation;
  const configuration = () => ({ gateway: options.gateway, catalogProvider: provider.id, catalogState: state });
  return {
    ...provider,
    getDefaultModelId: () => recommendation,
    getModels() {
      const result = invokeNative({ operation: "catalog.radius", ...configuration() });
      recordNative("catalog.radius", "*");
      return result.models;
    },
    getAllModels() {
      const result = invokeNative({ operation: "catalog.radius", ...configuration() });
      recordNative("catalog.radius", "*");
      return result.allModels;
    },
    async refreshModels(context) {
      recommendation = undefined;
      if (context.stored) {
        const result = await resolveRadiusCatalog({ ...configuration(), cachedModels: context.stored.models, cachedSource: context.stored.source }, context.signal);
        if (!await context.publish({ update: () => { state = result.state; } })) return;
      }
      if (!context.allowNetwork || context.signal.aborted) return;
      const result = await resolveRadiusCatalog({ ...configuration(), credential: context.credential }, context.signal);
      await context.publish({ persist: { models: result.allModels, source: result.source, checkedAt: Date.now() }, update: () => { state = result.state; recommendation = result.defaultModel; } });
    },
  };
}
