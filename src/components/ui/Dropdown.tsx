import React from "react";
import {
  Select,
  SelectContent,
  SelectItem,
  SelectItemIndicator,
  SelectTrigger,
} from "@ui-sdk/react/select";
import { useTranslation } from "react-i18next";
import { CheckmarkIcon, ChevronUpDownIcon } from "../icons/sf";

import { menuItemClass, popupPanelClass } from "./Menu";
import { fieldChrome } from "../shared/dialogChrome";

export interface DropdownOption {
  value: string;
  label: string;
  suffix?: string;
  disabled?: boolean;
}

interface DropdownProps {
  options: DropdownOption[];
  className?: string;
  selectedValue: string | null;
  onSelect: (value: string) => void;
  placeholder?: string;
  disabled?: boolean;
  onRefresh?: () => void;
  label?: string;
  describedBy?: string;
  /** Shown before the selected option, as in "Style: Formal". */
  prefix?: string;
}

// A compact value picker shared by Settings and onboarding, on the UI SDK's
// select: it opens as a list, moves with the arrow keys and typing, and
// returns focus to its button.
export const Dropdown: React.FC<DropdownProps> = ({
  options,
  selectedValue,
  onSelect,
  className = "",
  placeholder = "Select an option...",
  disabled = false,
  onRefresh,
  label,
  describedBy,
  prefix,
}) => {
  const { t } = useTranslation();
  const selectedOption = options.find(
    (option) => option.value === selectedValue,
  );

  return (
    <div className={`relative ${className || "w-[172px]"}`}>
      <Select
        value={selectedValue}
        // Busy: no changes, also not by typing a letter on the closed button.
        readOnly={disabled}
        onValueChange={(value) => {
          if (value !== null) onSelect(value);
        }}
        onOpenChange={(open, details) => {
          if (!open) return;
          if (disabled) details.cancel();
          else onRefresh?.();
        }}
      >
        <SelectTrigger
          aria-label={label}
          aria-describedby={describedBy}
          // Not the native `disabled`: a picker that is busy saving its
          // choice keeps keyboard focus.
          aria-disabled={disabled}
          className={`${fieldChrome} flex w-full items-center gap-2 min-h-[34px] ps-3 pe-2.5 text-start text-caption font-medium text-text-primary transition-colors ${
            disabled
              ? "cursor-not-allowed opacity-50"
              : "cursor-pointer hover:bg-surface-hover"
          }`}
        >
          <span className="min-w-0 flex-1 truncate">
            {prefix}
            {selectedOption?.label || placeholder}
          </span>
          {selectedOption?.suffix && (
            <span className="shrink-0 text-small tabular-nums text-text-muted">
              {selectedOption.suffix}
            </span>
          )}
          <ChevronUpDownIcon size={12} className="text-text-muted" />
        </SelectTrigger>
        <SelectContent
          align="end"
          sideOffset={4}
          collisionPadding={8}
          className={`${popupPanelClass} max-h-[min(240px,var(--available-height))] w-(--anchor-width)`}
        >
          {options.length === 0 ? (
            <div className="px-3 py-1.5 text-caption text-text-muted">
              {t("common.noOptionsFound")}
            </div>
          ) : (
            options.map((option) => (
              <SelectItem
                key={option.value}
                value={option.value}
                label={option.label}
                disabled={option.disabled}
                className={menuItemClass}
              >
                <span className="flex min-w-0 flex-1 items-center justify-between gap-2 whitespace-normal break-words">
                  <span>{option.label}</span>
                  {option.suffix && (
                    <span className="shrink-0 text-small tabular-nums text-text-muted">
                      {option.suffix}
                    </span>
                  )}
                </span>
                <SelectItemIndicator>
                  <CheckmarkIcon className="text-accent" />
                </SelectItemIndicator>
              </SelectItem>
            ))
          )}
        </SelectContent>
      </Select>
    </div>
  );
};
