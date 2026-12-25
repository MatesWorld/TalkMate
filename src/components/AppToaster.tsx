import {
  Toast,
  ToastAction,
  ToastDescription,
  ToastRegion,
  ToastTitle,
  type ToastType,
} from "@ui-sdk/react/toast";
import { CheckmarkIcon, SpinnerIcon, WarningSmallIcon } from "./icons/sf";
import { secondaryButtonClass } from "./shared/dialogChrome";

const icon = (type: ToastType) =>
  type === "success" ? (
    <CheckmarkIcon className="shrink-0 text-success" />
  ) : type === "error" ? (
    <WarningSmallIcon className="shrink-0 text-error" />
  ) : type === "warning" ? (
    <WarningSmallIcon className="shrink-0 text-warning" />
  ) : type === "loading" ? (
    <SpinnerIcon className="shrink-0 animate-spin text-text-muted" />
  ) : null;

/**
 * Where the app's toasts show: a short column in the bottom corner, above
 * every modal. Mounted once per window; call `toast()` from
 * `@ui-sdk/react/toast` anywhere to show one.
 */
export function AppToaster() {
  return (
    <ToastRegion side="bottom" align="end" maxVisible={3} className="toasts">
      {() => (
        <Toast className="toast flex items-center gap-3 rounded-lg border border-border bg-surface-raised px-4 py-3 text-caption text-text-primary shadow-lifted">
          {(state) => (
            <>
              {icon(state.type)}
              <div className="min-w-0 flex-1">
                <ToastTitle className="font-medium" />
                <ToastDescription className="text-text-secondary" />
              </div>
              <ToastAction
                className={`${secondaryButtonClass("compact")} shrink-0 whitespace-nowrap`}
              />
            </>
          )}
        </Toast>
      )}
    </ToastRegion>
  );
}
