import type { Result } from "@/bindings";

export function unwrapCommand<T>(result: Result<T, string>): T {
  if (result.status === "error") throw new Error(result.error);
  return result.data;
}

/** Settings commands include both plain returns and generated Result values. */
export function checkCommandResult(result: unknown): void {
  if (
    typeof result === "object" &&
    result !== null &&
    "status" in result &&
    result.status === "error" &&
    "error" in result
  ) {
    throw new Error(String(result.error));
  }
}
