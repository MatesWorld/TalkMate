import React, { useId } from "react";

// Native SettingsSection: a raised, hairline-bordered card. Rows inside
// separate with inset dividers (the card carries the horizontal padding, so
// dividers stop short of the edges, as native). `action` is a button beside
// the title, for the whole group.
export function SettingsGroup({
  title,
  namedRegion = false,
  action,
  children,
}: {
  title?: string;
  namedRegion?: boolean;
  action?: React.ReactNode;
  children: React.ReactNode;
}) {
  const titleId = useId();
  return (
    // Settings search finds a group with an action by its title, as it finds a row.
    <section
      aria-labelledby={namedRegion && title ? titleId : undefined}
      data-setting-row={action ? "" : undefined}
    >
      {title && (
        <div className="flex items-center justify-between gap-3 pb-2">
          <h4 id={titleId} className="px-1 text-eyebrow text-text-muted">
            {title}
          </h4>
          {action}
        </div>
      )}
      <div className="divide-y divide-border rounded-lg border border-border bg-surface-raised px-4">
        {children}
      </div>
    </section>
  );
}
