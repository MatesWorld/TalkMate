// Only the local worktree launcher supplies a label. A production build
// never follows development flags, even with a stray VITE_ environment value.
export const developmentLabel: string | undefined = import.meta.env.DEV
  ? import.meta.env.VITE_TALKMATE_DEV_LABEL
  : undefined;
