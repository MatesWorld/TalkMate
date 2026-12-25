import type { ComponentProps, ReactNode } from "react";
import {
  MenuCheckboxItem as MenuCheckboxItemPart,
  MenuContent,
  MenuItem as MenuItemPart,
  MenuItemIndicator,
  MenuRadioItem as MenuRadioItemPart,
  MenuSeparator,
} from "@ui-sdk/react/menu";
import { CheckmarkIcon } from "../icons/sf";

/**
 * TalkMate's look for the UI SDK's menu. The SDK gives the behaviour: it
 * opens from its trigger, moves with the arrow keys, closes on Escape or a
 * press outside, and returns focus to the trigger.
 *
 *   <Menu>
 *     <MenuTrigger aria-label="Sort">…</MenuTrigger>
 *     <MenuPanel label="Sort">
 *       <MenuItem onSelect={…}>Newest</MenuItem>
 *     </MenuPanel>
 *   </Menu>
 */
export { Menu, MenuRadioGroup, MenuTrigger } from "@ui-sdk/react/menu";

/** The shared popup box of menus and pickers; `motion.css` animates it. */
export const popupPanelClass =
  "popover-menu max-w-[calc(100vw-16px)] overflow-y-auto rounded-md border border-border bg-surface-raised p-1 shadow-lifted outline-none";

/** A row in a menu or picker. The highlighted row is the one the pointer or
    the arrow keys are on. */
export const menuItemClass =
  "flex min-h-[34px] w-full cursor-pointer items-center justify-between gap-3 rounded-sm px-2.5 py-2 text-start text-caption text-text-primary outline-none data-highlighted:bg-surface-hover data-disabled:cursor-not-allowed data-disabled:opacity-40";

/** The menu's popup. It opens below its trigger and flips when short of room. */
export function MenuPanel({
  label,
  width = 172,
  placement = "below",
  tall = false,
  container,
  children,
}: {
  label: string;
  /** "max-content" fits the menu to its items. */
  width?: number | "max-content";
  /** "side" opens beside the trigger and "above" over it, for menus at the
      bottom of a sidebar. */
  placement?: "below" | "side" | "above";
  /** Grows to the room it has, where every item must stay in view. */
  tall?: boolean;
  /** Where the popup is put on the page, if not beside its trigger. */
  container?: Element;
  children: ReactNode;
}) {
  return (
    <MenuContent
      aria-label={label}
      side={
        placement === "side"
          ? "inline-end"
          : placement === "above"
            ? "top"
            : "bottom"
      }
      align={placement === "above" ? "start" : "end"}
      sideOffset={placement === "below" ? 4 : 8}
      collisionPadding={8}
      container={container}
      style={{ width }}
      className={`${popupPanelClass} ${tall ? "min-w-[200px] max-h-(--available-height)" : "max-h-[min(240px,var(--available-height))]"}`}
    >
      {children}
    </MenuContent>
  );
}

export function MenuItem({
  className = "",
  ...props
}: ComponentProps<typeof MenuItemPart> & { className?: string }) {
  return (
    <MenuItemPart className={`${menuItemClass} ${className}`} {...props} />
  );
}

/** A line between groups of items. */
export function MenuDivider() {
  return <MenuSeparator className="mx-1.5 my-1 h-px bg-border" />;
}

/** A choice in a `MenuRadioGroup`; the chosen one shows a checkmark. */
export function MenuRadioItem({
  children,
  ...props
}: ComponentProps<typeof MenuRadioItemPart>) {
  return (
    <MenuRadioItemPart className={menuItemClass} closeOnSelect {...props}>
      {children as ReactNode}
      <MenuItemIndicator>
        <CheckmarkIcon className="text-accent" />
      </MenuItemIndicator>
    </MenuRadioItemPart>
  );
}

/** An on-or-off choice that leaves the menu open; a checkmark leads it. */
export function MenuCheckItem({
  children,
  ...props
}: ComponentProps<typeof MenuCheckboxItemPart>) {
  return (
    <MenuCheckboxItemPart
      className={`${menuItemClass} justify-start gap-2`}
      closeOnSelect={false}
      {...props}
    >
      <span className="flex w-4 shrink-0 justify-center">
        <MenuItemIndicator>
          <CheckmarkIcon size={14} />
        </MenuItemIndicator>
      </span>
      {children as ReactNode}
    </MenuCheckboxItemPart>
  );
}
