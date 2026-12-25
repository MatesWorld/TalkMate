import React from "react";

interface SettingContainerProps {
  title: string;
  /** What the setting does, shown under its name. */
  description: string;
  /** A second line under the name, such as the setting's current state. */
  caption?: React.ReactNode;
  /** The id of the lines under the name, for the control they describe. */
  captionId?: string;
  children: React.ReactNode;
  grouped?: boolean;
  disabled?: boolean;
  /** At least 56px tall, for rows of shortcut fields. */
  tall?: boolean;
}

/**
 * A settings row: the name on the left, with any explanation always in view
 * under it, and the control at the right edge (DESIGN.md, "Settings rows").
 * A row with no explanation keeps its compact height.
 */
export const SettingContainer: React.FC<SettingContainerProps> = ({
  title,
  description,
  caption,
  captionId,
  children,
  grouped = false,
  disabled = false,
  tall = false,
}) => {
  const hasHelp = Boolean(description || caption);
  // Every row carries `data-setting-row` so Settings search can find it by
  // its title (see revealSettingRow). Grouped rows carry no side padding of
  // their own; the SettingsGroup card provides it so dividers render inset.
  return (
    <div
      data-setting-row
      className={`flex items-center justify-between ${
        hasHelp
          ? "gap-5 py-3"
          : tall
            ? "min-h-14 gap-5 py-2.5"
            : "min-h-11 gap-4 py-1.5"
      } ${grouped ? "" : "rounded-lg border border-border px-4"}`}
    >
      <div className={`min-w-0 ${disabled ? "opacity-50" : ""}`}>
        <h3 className="text-caption text-text-primary">{title}</h3>
        {hasHelp && (
          <div id={captionId} className="text-supporting text-text-secondary">
            {description && <p>{description}</p>}
            {caption && <p>{caption}</p>}
          </div>
        )}
      </div>
      <div className="relative flex shrink-0 items-center">{children}</div>
    </div>
  );
};
