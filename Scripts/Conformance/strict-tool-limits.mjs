import { registerSessionResourceCleanup } from "pi-conformance:session-resources";
import { invokeNative, recordNative } from "./native-operations.mjs";
export function strictToolRejectionReason(message) {
  const result = invokeNative({ operation: "strict.reason", message });
  recordNative("strict.reason", "*");
  return result ?? undefined;
}

const operations = [];
export function markStrictToolsRejected(session) { operations.push({ mark: true, session }); }
registerSessionResourceCleanup(session => operations.push({ cleanup: true, session }));
export function haveStrictToolsBeenRejected(session) {
  const result = invokeNative({ operation: "strict.session", operations, session });
  recordNative("strict.session", "*");
  return result;
}
