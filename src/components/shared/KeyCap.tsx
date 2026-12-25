import React from "react";

/** A keycap: the key's own name, drawn like the key. */
export const KeyCap: React.FC<{ children: React.ReactNode }> = ({
  children,
}) => (
  <kbd className="inline-flex h-6 min-w-6 items-center justify-center rounded-xs border border-border-strong bg-surface-raised px-1.5 font-sans text-xs font-medium text-text-primary shadow-[0_1px_0_var(--color-border)]">
    {children}
  </kbd>
);
