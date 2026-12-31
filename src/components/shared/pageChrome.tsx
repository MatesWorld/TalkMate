import React, { useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import {
  type IconComponent,
  MagnifyingGlassIcon,
  PencilIcon,
  PlusIcon,
  SortIcon,
  TrashIcon,
} from "../icons/sf";

import { SecondaryButton, fieldChrome } from "./dialogChrome";
import {
  Menu,
  MenuPanel,
  MenuRadioGroup,
  MenuRadioItem,
  MenuTrigger,
} from "../ui/Menu";

// The collection-page chrome shared by Notes, Vocabulary and Voice
// Shortcuts: a page title with a quiet "New …" button, a tool row carrying the
// count, search, the sort menu, clickable rows with edit and delete
// buttons, and the centered empty state. Home uses the empty state too.

export const SORT_ORDERS = ["newest", "oldest", "alphabetical"] as const;
export type SortOrder = (typeof SORT_ORDERS)[number];

export function sortCollection<T>(
  items: readonly T[],
  order: SortOrder,
  date: (item: T) => string,
  title: (item: T) => string,
) {
  return [...items].sort((a, b) => {
    switch (order) {
      case "newest":
        return date(b).localeCompare(date(a));
      case "oldest":
        return date(a).localeCompare(date(b));
      case "alphabetical":
        return title(a).localeCompare(title(b), undefined, {
          sensitivity: "base",
        });
    }
  });
}

/** The page's outer padding, matching the native content panel. */
export const CollectionPage: React.FC<{ children: React.ReactNode }> = ({
  children,
}) => (
  <div className="flex flex-col px-11 max-[1099px]:px-6 pt-[38px] pb-12 text-start">
    {children}
  </div>
);

export const PageHeader: React.FC<{
  title: string;
  addLabel: string;
  onAdd: () => void;
}> = ({ title, addLabel, onAdd }) => (
  <div className="flex items-center gap-6">
    <h1 className="flex-1 text-heading-1 text-text-primary">{title}</h1>
    <SecondaryButton
      onClick={onAdd}
      className="inline-flex items-center gap-1.5 ps-4"
    >
      <PlusIcon />
      {addLabel}
    </SecondaryButton>
  </div>
);

/** The quiet 32px icon button of the tool row. */
const toolButtonClass =
  "flex h-8 w-8 cursor-pointer items-center justify-center rounded-md text-text-muted transition-[color,background-color,scale] duration-100 hover:bg-overlay-hover hover:text-text-primary active:scale-[0.94]";

/** The tool row above the list: the count, then search and the sort menu. Search is an icon that opens a field. A page shows it once it has an
    item, and keeps it when a search finds nothing. */
export const SearchRow: React.FC<{
  value: string;
  onChange: (value: string) => void;
  placeholder: string;
  count: string;
  order: SortOrder;
  onOrderChange: (order: SortOrder) => void;
}> = ({ value, onChange, placeholder, count, order, onOrderChange }) => {
  const [isSearching, setIsSearching] = useState(false);
  const isOpen = isSearching || value !== "";
  const searchButton = useRef<HTMLButtonElement>(null);
  // Escape closed the field: focus goes back to the button that opened it.
  const refocus = useRef(false);
  useEffect(() => {
    if (!isOpen && refocus.current) searchButton.current?.focus();
    refocus.current = false;
  }, [isOpen]);

  return (
    <div className="mt-[30px] flex h-8 items-center gap-4">
      <span className="flex h-8 min-w-0 flex-1 items-center truncate text-caption font-medium tabular-nums text-text-muted">
        {count}
      </span>
      {isOpen && (
        <div
          className={`${fieldChrome} flex h-8 w-[260px] max-w-full items-center gap-2 px-2.5`}
        >
          <MagnifyingGlassIcon className="shrink-0 text-text-muted" />
          <input
            autoFocus
            value={value}
            onChange={(event) => onChange(event.target.value)}
            onFocus={() => setIsSearching(true)}
            onBlur={() => setIsSearching(false)}
            onKeyDown={(event) => {
              if (event.key === "Escape") {
                refocus.current = true;
                onChange("");
                setIsSearching(false);
              }
            }}
            placeholder={placeholder}
            aria-label={placeholder}
            className="min-w-0 flex-1 bg-transparent text-caption text-text-primary outline-none placeholder:text-text-whisper"
          />
        </div>
      )}
      <div className="flex items-center gap-1">
        {!isOpen && (
          <button
            type="button"
            ref={searchButton}
            onClick={() => setIsSearching(true)}
            data-tip={placeholder}
            aria-label={placeholder}
            className={toolButtonClass}
          >
            <MagnifyingGlassIcon />
          </button>
        )}
        <SortMenu order={order} onSelect={onOrderChange} />
      </div>
    </div>
  );
};

/** The sort dropdown: the orders, a check on the active one. */
const SortMenu: React.FC<{
  order: SortOrder;
  onSelect: (order: SortOrder) => void;
}> = ({ order, onSelect }) => {
  const { t } = useTranslation();

  return (
    <Menu>
      <MenuTrigger
        data-tip={t("talkmateUi.collection.sort")}
        aria-label={t("talkmateUi.collection.sort")}
        className={toolButtonClass}
      >
        <SortIcon />
      </MenuTrigger>
      <MenuPanel label={t("talkmateUi.collection.sort")}>
        <MenuRadioGroup value={order} onValueChange={onSelect}>
          {SORT_ORDERS.map((candidate) => (
            <MenuRadioItem key={candidate} value={candidate}>
              {t(`talkmateUi.collection.sortOrder.${candidate}`)}
            </MenuRadioItem>
          ))}
        </MenuRadioGroup>
      </MenuPanel>
    </Menu>
  );
};

/** The 32pt quiet icon tile from the native row chrome. */
const RowIconButton: React.FC<{
  label: string;
  isDestructive?: boolean;
  onClick: () => void;
  children: React.ReactNode;
}> = ({ label, isDestructive, onClick, children }) => (
  <button
    type="button"
    onClick={onClick}
    data-tip={label}
    aria-label={label}
    className={`flex h-8 w-8 cursor-pointer items-center justify-center rounded-md text-text-muted transition-[color,background-color,scale] duration-100 active:scale-[0.94] ${
      isDestructive
        ? "hover:bg-error-soft hover:text-error"
        : "hover:bg-surface-hover-tile hover:text-accent"
    }`}
  >
    {children}
  </button>
);

const FIRST_ROWS = 60;

/** The rows of a long list, drawn as they are scrolled to: the first ones,
    then twice as many each time the end comes near. */
export function GrowingRows<T>({
  items,
  children,
}: {
  items: readonly T[];
  children: (item: T) => React.ReactNode;
}) {
  const [count, setCount] = useState(FIRST_ROWS);
  const nearEnd = useRef<HTMLDivElement>(null);
  const hasMore = count < items.length;
  useEffect(() => {
    if (!hasMore || !nearEnd.current) return;
    // Observed again after each growth, so an end still in view grows again.
    const observer = new IntersectionObserver(([entry]) => {
      if (entry.isIntersecting) setCount(count * 2);
    });
    observer.observe(nearEnd.current);
    return () => observer.disconnect();
  }, [hasMore, count]);
  return (
    <>
      {items.slice(0, count).map(children)}
      {hasMore && (
        <div className="relative" aria-hidden="true">
          {/* Reaches up over the last rows, so more are drawn before the end
              shows. The observer's own margin does not work in a scroller. */}
          <div
            ref={nearEnd}
            className="pointer-events-none absolute bottom-0 h-[800px] w-px"
          />
        </div>
      )}
    </>
  );
}

/** The card the rows sit in: the page's own shade, rounded, hairline-ringed. */
export const RowCard: React.FC<{ children: React.ReactNode }> = ({
  children,
}) => (
  <div className="overflow-hidden rounded-lg border border-border bg-surface">
    <div className="divide-y divide-border">{children}</div>
  </div>
);

/**
 * One row in a RowCard. Clicking anywhere opens the item, the same as its
 * edit button; the edit button is the keyboard path to it.
 */
export const CollectionRow: React.FC<{
  onOpen: () => void;
  onDelete: () => void;
  children: React.ReactNode;
}> = ({ onOpen, onDelete, children }) => {
  const { t } = useTranslation();
  return (
    <div
      onClick={onOpen}
      className="flex min-h-[62px] cursor-pointer items-center gap-4 px-[22px] transition-colors hover:bg-surface-hover"
    >
      {children}
      <div
        className="ms-auto flex shrink-0 items-center gap-1"
        // The buttons act on their own, not as a click on the row.
        onClick={(event) => event.stopPropagation()}
      >
        <RowIconButton label={t("talkmateUi.common.edit")} onClick={onOpen}>
          <PencilIcon />
        </RowIconButton>
        <RowIconButton
          label={t("talkmateUi.common.delete")}
          isDestructive
          onClick={onDelete}
        >
          <TrashIcon size={16} />
        </RowIconButton>
      </div>
    </div>
  );
};

/** The grid a mapped row sits on (spoken form, arrow, result), so every row in
    a list lines up in columns. */
export const mappedRowClass =
  "grid min-w-0 flex-1 grid-cols-[minmax(140px,30%)_20px_minmax(0,1fr)] items-center gap-x-2 text-[15px]";

/** Shared empty and no-results presentation for every list: a quiet line, with
    an icon when the list has never had anything in it. */
export const EmptyState: React.FC<{
  title: string;
  icon?: IconComponent;
}> = ({ title, icon: Icon }) => (
  <div
    className={`flex flex-col items-center justify-center gap-1 px-6 py-12 text-center text-caption text-text-muted ${
      Icon ? "min-h-[50vh]" : "min-h-[120px]"
    }`}
  >
    {Icon && (
      <span className="mb-3 flex size-12 items-center justify-center rounded-lg bg-surface-hover-tile text-text-secondary [&>svg]:size-6">
        <Icon />
      </span>
    )}
    <p>{title}</p>
  </div>
);
