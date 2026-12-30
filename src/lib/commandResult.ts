import type { Result } from "@/bindings";

export function unwrapCommand<T>(result: Result<T, string>): T {
  if (result.status === "error") throw new Error(result.error);
  return result.data;
}
