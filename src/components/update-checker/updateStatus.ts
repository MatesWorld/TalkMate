import { create } from "zustand";

/** Where the updater is, as the Settings update button shows it. */
export type UpdateStatus =
  /** `upToDate`: the last check found nothing newer. */
  | { kind: "idle"; upToDate: boolean }
  | { kind: "checking" }
  | { kind: "downloading" }
  /** Downloaded and verified; installing is a restart. */
  | { kind: "ready"; version: string };

/**
 * The updater's state, written by UpdateNotifier and read by the update
 * button. `press` is the button's click: a quiet check, or the ready dialog.
 */
export const useUpdateStatus = create<{
  status: UpdateStatus;
  press: () => void;
}>(() => ({
  status: { kind: "idle", upToDate: false },
  press: () => {},
}));

export const setUpdateStatus = (status: UpdateStatus) =>
  useUpdateStatus.setState({ status });
