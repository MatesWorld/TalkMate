import { invoke } from "@tauri-apps/api/core";

/** Send operational failures to the existing local log without displaying UI. */
export function logInternalError(operation: string, error: unknown): void {
  const message = `${operation}: ${String(error)}`;
  console.error(message);
  void invoke("plugin:log|log", {
    level: 5,
    message,
    location: "recovery",
  }).catch((logError) =>
    console.warn("Could not write internal log", logError),
  );
}
