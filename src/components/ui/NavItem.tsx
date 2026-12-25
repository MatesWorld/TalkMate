import React from "react";
import type { IconComponent } from "../icons/sf";

// One row layout for every sidebar item (here and in the Settings modal):
// icon in a fixed column, then the title. Selection is a neutral grey tile
// with primary text and a filled icon; no accent colour and no marker bar
// (DESIGN.md, "Sidebar selection"). Unselected items have a muted title and
// icon. Hover is a wash. The icon has less space around it than the text does.
export const NavItem: React.FC<{
  label: string;
  icon: IconComponent;
  height: number;
  isActive: boolean;
  onClick: () => void;
  /** Shows only the icon in a narrow window, for the app sidebar's rail. */
  rail?: boolean;
}> = ({ label, icon: Icon, height, isActive, onClick, rail }) => {
  return (
    <button
      className={`relative flex items-center gap-2.5 ps-2.5 pe-3 w-full rounded-sm cursor-pointer transition-colors ${
        rail ? "max-[1099px]:justify-center max-[1099px]:px-0" : ""
      } ${isActive ? "bg-nav-selection text-nav-selection-text" : "text-text-muted hover:bg-overlay-hover"}`}
      style={{ height }}
      onClick={onClick}
      data-tip={label}
      data-tip-side={rail ? "rail" : undefined}
      aria-label={label}
      aria-current={isActive ? "page" : undefined}
    >
      <span className="w-5 flex justify-center shrink-0">
        <Icon filled={isActive} />
      </span>
      <span
        className={`text-caption font-medium truncate ${
          rail ? "max-[1099px]:hidden" : ""
        }`}
      >
        {label}
      </span>
    </button>
  );
};
