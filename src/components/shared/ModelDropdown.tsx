import {
  Fragment,
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
  type KeyboardEvent,
  type ReactNode,
} from "react";
import { cn } from "@/lib/cn";
import {
  CheckmarkIcon,
  ChevronRightIcon,
  DownloadIcon,
  ExternalLinkIcon,
  TrashIcon,
  XmarkIcon,
} from "../icons/sf";
import { Button } from "../shadcn/button";
import {
  Select,
  SelectContent,
  SelectGroup,
  SelectItem,
  SelectLabel,
  SelectSeparator,
  SelectTrigger,
} from "../shadcn/select";

// The model dropdown of the AI model settings, shared by the app and
// ServeMate's page. It is drawn from what it is given: it asks nothing of
// either, and every word on it is passed in, so the app can translate it.

/** The width of every control in a settings row. */
export const CONTROL_WIDTH = 172;
/** The widths of the dropdown's panes: the list, at least as wide as the
    trigger with the popup's own border, and wider for a long name; the
    model's details; and what more the details can show. */
const LIST = CONTROL_WIDTH - 1;
const LIST_MAX = 240;
const DETAILS = 216;
const EXTRA = 220;
const POPUP_PAD = 8;
const POPUP_BORDER = 2;
/** How long the pointer rests on a model before the details are its own. */
const REST = 120;

type LayoutMode = "trailing" | "stack";
type PopupLayout = {
  mode: LayoutMode;
  align: "start" | "end";
  extraBelow: boolean;
  stackWidth: number;
};

const DEFAULT_LAYOUT: PopupLayout = {
  mode: "trailing",
  align: "start",
  extraBelow: false,
  stackWidth: DETAILS + POPUP_BORDER,
};

/** Keep details after the list. Shift the popup as a whole near the window edge. */
function computeLayout(
  trigger: DOMRect,
  viewportWidth: number,
  listWidth: number,
  hasDetails: boolean,
  hasExtra: boolean,
  rtl: boolean,
): PopupLayout {
  const clampedList = Math.max(
    CONTROL_WIDTH,
    Math.min(LIST_MAX, Math.ceil(listWidth)),
  );
  const startEdge = rtl ? viewportWidth - trigger.right : trigger.left;
  const endEdge = rtl ? viewportWidth - trigger.left : trigger.right;
  const trailingRoom = viewportWidth - startEdge - clampedList;
  const needDetails = DETAILS + POPUP_BORDER + POPUP_PAD;
  const needExtra = DETAILS + EXTRA + POPUP_BORDER + POPUP_PAD;
  const stackWidth = Math.max(
    0,
    Math.min(
      viewportWidth - POPUP_PAD * 2,
      Math.max(clampedList, DETAILS) + POPUP_BORDER,
    ),
  );

  if (!hasDetails) {
    const fitsTrailing =
      viewportWidth - startEdge >= clampedList + POPUP_BORDER + POPUP_PAD;
    return {
      mode: "trailing",
      align: fitsTrailing ? "start" : "end",
      extraBelow: false,
      stackWidth,
    };
  }
  if (trailingRoom >= needDetails) {
    return {
      mode: "trailing",
      align: "start",
      extraBelow: hasExtra && trailingRoom < needExtra,
      stackWidth,
    };
  }
  if (viewportWidth >= clampedList + needDetails + POPUP_PAD) {
    return {
      mode: "trailing",
      align: "end",
      extraBelow:
        hasExtra && viewportWidth < clampedList + needExtra + POPUP_PAD,
      stackWidth,
    };
  }
  return {
    mode: "stack",
    align: endEdge >= stackWidth + POPUP_PAD ? "end" : "start",
    extraBelow: false,
    stackWidth,
  };
}

const sameLayout = (a: PopupLayout, b: PopupLayout) =>
  a.mode === b.mode &&
  a.align === b.align &&
  a.extraBelow === b.extraBelow &&
  a.stackWidth === b.stackWidth;

/** What the end of a model's row shows: a tick for the one in use, a
    download mark for one not here yet, how far its download is, 0 to 1, or
    a link mark for a row that opens a page. */
export type ModelMark = "in-use" | "download" | "opens" | number | null;
/** A word beside a model's name: "New", or "Deprecated" (`warn`). */
export type ModelTag = { text: string; warn?: boolean };
export type ModelChoice = {
  id: string;
  name: string;
  mark?: ModelMark;
  tag?: ModelTag;
  disabled?: boolean;
  title?: string;
};
/** The list, in groups. A group without a label has a line above it. */
export type ModelChoices = { label?: string; items: ModelChoice[] }[];

/** The third pane, beside the details: open while asked for, until the
    dropdown closes. */
export type Extra = { open: boolean; show: () => void; toggle: () => void };

export const percent = (part: number) => `${Math.floor(part * 100)}%`;

/**
 * The model list and its details stay in the same order. Languages go
 * underneath when space is tight. On narrow screens all three panes stack.
 *
 *   <ModelDropdown label="Speech" value={inUse} choices={…}
 *     trigger={name} details={(id, extra) => <ModelDetails …/>}
 *     onChoose={use} />
 */
export function ModelDropdown({
  label,
  value,
  choices,
  trigger,
  compactTrigger = false,
  progress,
  details,
  extra,
  canChoose = () => true,
  onChoose,
  open,
  onOpenChange,
}: {
  /** What the dropdown chooses, for a screen reader and an agent. */
  label: string;
  /** The id of the choice in use; null when none is. */
  value: string | null;
  choices: ModelChoices;
  /** What the trigger shows. */
  trigger: ReactNode;
  /** Slightly tighter trigger tracking for long provider/model names. */
  compactTrigger?: boolean;
  /** How far a download is, 0 to 1, as a line under the trigger. */
  progress?: number | null;
  /** The details pane of the choice with `id`. */
  details: (id: string, extra: Extra) => ReactNode;
  /** The third pane for `id`, while `extra` is open; null when it has none. */
  extra?: (id: string) => ReactNode;
  /** False for a choice that cannot be made now: pressing it only shows its
      details. */
  canChoose?: (id: string) => boolean;
  onChoose: (id: string) => void;
  /** Given to open the list from elsewhere on the page. */
  open?: boolean;
  onOpenChange?: (open: boolean) => void;
}) {
  // The choice the details are of: the one the arrow keys are on, or the
  // one the pointer rests on. A pointer that only crosses a model on its way
  // to the details does not change them, or Delete there would change under
  // it to another model's. `looked` is the choice the pointer is on, and
  // `rest` the timer that makes it the one looked at.
  const [internalOpen, setInternalOpen] = useState(false);
  const isOpen = open ?? internalOpen;
  const triggerRef = useRef<HTMLButtonElement | null>(null);
  const listRef = useRef<HTMLDivElement | null>(null);
  const naturalListWidth = useRef<number>(196);
  const [layout, setLayout] = useState<PopupLayout>(DEFAULT_LAYOUT);
  const [lookedAt, setLookedAt] = useState<string | null>(null);
  const looked = useRef<string | null>(null);
  const rest = useRef<number | undefined>(undefined);
  const settle = (id: string | null) => {
    window.clearTimeout(rest.current);
    if (id !== null)
      rest.current = window.setTimeout(() => setLookedAt(id), REST);
  };
  useEffect(() => () => window.clearTimeout(rest.current), []);
  // The choice whose press was refused: the press asks to close the list
  // right after, and finds it here.
  const refused = useRef<{ id: string; event?: Event } | null>(null);
  const [extraOpen, setExtraOpen] = useState(false);
  const all = choices.flatMap((group) => group.items);
  const about =
    all.find((one) => one.id === lookedAt && !one.disabled) ??
    all.find((one) => one.id === value && !one.disabled) ??
    all.find((one) => !one.disabled) ??
    all[0];
  const more = about && extraOpen ? extra?.(about.id) : null;
  const hasDetails = !!about;
  const hasExtra = !!more;

  const updateLayout = useCallback(
    (measureList: boolean, nextHasExtra = hasExtra) => {
      const triggerEl = triggerRef.current;
      if (!triggerEl) return;
      const listEl = listRef.current;
      if (measureList && listEl && layout.mode !== "stack") {
        // Use layout width (not getBoundingClientRect) so enter scale(0.96)
        // never under-measures the list.
        const measured = listEl.offsetWidth;
        if (measured > 0) naturalListWidth.current = measured;
      }
      const vw =
        window.visualViewport?.width ?? document.documentElement.clientWidth;
      const rtl = getComputedStyle(triggerEl).direction === "rtl";
      const next = computeLayout(
        triggerEl.getBoundingClientRect(),
        vw,
        naturalListWidth.current,
        hasDetails,
        nextHasExtra,
        rtl,
      );
      setLayout((current) => (sameLayout(current, next) ? current : next));
    },
    [hasDetails, hasExtra, layout.mode],
  );

  useLayoutEffect(() => {
    if (!isOpen) return;
    updateLayout(true);
    const onResize = () => updateLayout(true);
    window.addEventListener("resize", onResize);
    return () => window.removeEventListener("resize", onResize);
  }, [isOpen, choices, hasDetails, hasExtra, updateLayout]);
  const control: Extra = {
    open: extraOpen,
    show: () => setExtraOpen(true),
    toggle: () => setExtraOpen(!extraOpen),
  };
  // The list takes Enter and Space for choosing the model it highlights:
  // the buttons in the panes beside it keep them for themselves.
  const ownKeys = (event: KeyboardEvent) => {
    if (event.key === "Enter" || event.key === " ") event.stopPropagation();
  };

  // Tab goes from the list to the buttons in the panes beside it, and
  // Shift+Tab back, pane by pane: without this the list closes on
  // Tab, and a keyboard never reaches Delete or Languages.
  const from = useRef<HTMLElement | null>(null);
  const tabKey = (event: KeyboardEvent<HTMLElement>) => {
    if (event.key !== "Tab") return;
    // The details stay as they are once the focus goes to their buttons.
    settle(null);
    const buttons = [
      ...event.currentTarget.querySelectorAll<HTMLElement>(
        "[data-pane] button:not([disabled])",
      ),
    ];
    const at = buttons.indexOf(document.activeElement as HTMLElement);
    const to = event.shiftKey
      ? at === 0
        ? from.current
        : buttons[at - 1]
      : buttons[at + 1];
    if (!to) return;
    if (at < 0) from.current = document.activeElement as HTMLElement;
    event.preventDefault();
    event.stopPropagation();
    to.focus();
  };

  // A button that had the focus can go, as Delete does once its model is
  // deleted: the focus then returns to the list, so the keys still work.
  useEffect(() => {
    if (from.current?.isConnected && document.activeElement === document.body)
      from.current.focus();
  });

  return (
    <Select
      value={value}
      open={open}
      onOpenChange={(next, change) => {
        // A choice that cannot be made keeps the list open on its details.
        const pressed = refused.current;
        refused.current = null;
        if (
          !next &&
          change.reason === "item-press" &&
          pressed !== null &&
          pressed.event === change.event
        ) {
          settle(null);
          setLookedAt(pressed.id);
          return change.cancel();
        }
        settle(null);
        if (next) {
          from.current = null;
          setLookedAt(null);
          looked.current = null;
          setExtraOpen(false);
          updateLayout(false, false);
        }
        setInternalOpen(next);
        onOpenChange?.(next);
      }}
      onHighlight={(id, { event }) => {
        if (id === null) return;
        if (all.find((one) => one.id === id)?.disabled) return;
        looked.current = id;
        const pointer =
          event?.type.startsWith("pointer") || event?.type.startsWith("mouse");
        if (pointer) return settle(id);
        settle(null);
        setLookedAt(id);
      }}
      onValueChange={(id, change) => {
        if (id === null || id === value) return;
        if (all.find((one) => one.id === id)?.disabled) return change.cancel();
        if (!canChoose(id)) {
          if (change.reason === "item-press")
            refused.current = { id, event: change.event };
          return change.cancel();
        }
        onChoose(id);
      }}
    >
      <SelectTrigger
        ref={triggerRef}
        aria-label={label}
        className={
          compactTrigger
            ? "gap-1 ps-2.5 pe-2 tracking-[-0.2px]"
            : "gap-1.5 ps-3 pe-2.5"
        }
      >
        {trigger}
        {progress != null && (
          <i
            className="absolute bottom-0 left-0 h-0.5 bg-accent transition-[width] duration-150 ease-linear"
            style={{ width: percent(progress) }}
          />
        )}
      </SelectTrigger>
      <SelectContent
        align={layout.align}
        data-layout={layout.mode}
        data-extra-below={layout.extraBelow && more ? "" : undefined}
        onKeyDownCapture={tabKey}
        style={
          layout.mode === "stack"
            ? { width: layout.stackWidth }
            : layout.extraBelow && more
              ? {
                  gridTemplateColumns: `auto ${DETAILS}px`,
                }
              : undefined
        }
        className={cn(
          "max-h-[min(440px,var(--available-height))] p-0",
          layout.mode === "stack"
            ? "flex flex-col overflow-x-hidden overflow-y-auto"
            : layout.extraBelow && more
              ? "grid overflow-x-hidden overflow-y-auto"
              : "flex flex-row overflow-hidden",
        )}
      >
        <div
          ref={listRef}
          data-choices
          style={
            layout.mode === "stack"
              ? undefined
              : { minWidth: LIST, maxWidth: LIST_MAX }
          }
          onPointerMove={(event) => {
            if (event.pointerType !== "touch") settle(looked.current);
          }}
          onPointerLeave={() => settle(null)}
          className={cn(
            "shrink-0 p-1",
            layout.mode === "stack"
              ? "w-full border-b border-border"
              : layout.extraBelow && more
                ? "col-start-1 row-start-1 border-e border-border"
                : cn("overflow-y-auto", "border-e border-border"),
          )}
        >
          {choices.map((group, index) => (
            <Fragment key={group.label ?? index}>
              {!group.label && index > 0 && <SelectSeparator />}
              <SelectGroup>
                {group.label && <SelectLabel>{group.label}</SelectLabel>}
                {group.items.map((choice) => (
                  <SelectItem
                    key={choice.id}
                    value={choice.id}
                    label={choice.name}
                    disabled={choice.disabled}
                    title={choice.title}
                    end={
                      <>
                        {choice.tag && <Tag tag={choice.tag} />}
                        <Mark mark={choice.mark ?? null} />
                      </>
                    }
                    className={cn(
                      "gap-2",
                      choice.mark === "in-use" ? "font-medium" : "",
                    )}
                  >
                    {choice.name}
                  </SelectItem>
                ))}
              </SelectGroup>
            </Fragment>
          ))}
        </div>
        {about && (
          <div
            data-pane
            data-details-pane
            style={layout.mode === "stack" ? undefined : { width: DETAILS }}
            onKeyDown={ownKeys}
            className={cn(
              "flex shrink-0 flex-col px-3.5 pt-2.5 pb-3",
              layout.mode === "stack"
                ? "w-full"
                : layout.extraBelow && more
                  ? "col-start-2 row-start-1"
                  : "overflow-y-auto",
            )}
          >
            {details(about.id, control)}
          </div>
        )}
        {more && (
          <div
            data-pane
            data-extra-pane
            style={
              layout.mode === "stack" || layout.extraBelow
                ? undefined
                : { width: EXTRA }
            }
            className={cn(
              "shrink-0 px-3 pt-3 pb-3",
              layout.mode === "stack"
                ? "w-full border-t border-border"
                : layout.extraBelow
                  ? "col-span-2 row-start-2 w-0 min-w-full border-t border-border"
                  : cn("overflow-y-auto", "border-s border-border"),
            )}
          >
            {more}
          </div>
        )}
      </SelectContent>
    </Select>
  );
}

function Tag({ tag }: { tag: ModelTag }) {
  return (
    <span
      className={`shrink-0 rounded-full px-1.5 text-eyebrow ${tag.warn ? "bg-warning/15 text-warning" : "bg-accent/15 text-accent"}`}
    >
      {tag.text}
    </span>
  );
}

/** The tag of a model that is new, or deprecated: one that `retires` on a
    day, as `YYYY-MM-DD`. */
export function modelTag(
  model: { new?: boolean; retires?: string | null },
  words: { new: string; deprecated: string },
): ModelTag | undefined {
  if (model.retires) return { text: words.deprecated, warn: true };
  if (model.new) return { text: words.new };
}

/** A day as `YYYY-MM-DD`, as `language` writes it: "1 Mar 2027". */
export const shownDay = (day: string, language: string) =>
  new Date(`${day}T00:00:00Z`).toLocaleDateString(language, {
    dateStyle: "medium",
    timeZone: "UTC",
  });

function Mark({ mark }: { mark: ModelMark }) {
  if (mark === null) return null;
  return (
    <span className="flex shrink-0 items-center text-supporting text-text-muted tabular-nums">
      {typeof mark === "number" ? (
        percent(mark)
      ) : mark === "in-use" ? (
        <CheckmarkIcon className="text-text-primary" />
      ) : mark === "opens" ? (
        <ExternalLinkIcon size={13} />
      ) : (
        <DownloadIcon size={13} />
      )}
    </span>
  );
}

/** The details pane: the model's name, an action at its top right,
    an optional compact header sub-row, a warning such as the day it retires,
    then what is known of it. */
export function ModelDetails({
  name,
  nameTitle,
  action,
  subHeader,
  truncateName = true,
  warning,
  children,
}: {
  name: string;
  /** Optional tooltip on the heading, such as a plan's selected model. */
  nameTitle?: string;
  action?: ReactNode;
  /** Optional compact action block kept inside the header. */
  subHeader?: ReactNode;
  /** False keeps a provider name fully readable beside compact actions. */
  truncateName?: boolean;
  warning?: string;
  children?: ReactNode;
}) {
  return (
    <>
      <div
        data-details-header
        className={subHeader ? "mb-1.5 space-y-1" : "mb-1"}
      >
        <div
          className={cn(
            "flex min-h-[30px] items-center",
            truncateName
              ? "gap-2"
              : "flex-wrap justify-between gap-x-1 gap-y-0.5",
          )}
        >
          <h4
            title={nameTitle}
            className={cn(
              "m-0 text-caption font-semibold text-text-primary",
              truncateName
                ? "me-auto min-w-0 truncate"
                : "tracking-[-0.2px] whitespace-nowrap",
            )}
          >
            {name}
          </h4>
          {action}
        </div>
        {subHeader}
      </div>
      {warning && (
        <p className="m-0 mb-1.5 text-eyebrow font-normal text-warning">
          {warning}
        </p>
      )}
      {children}
    </>
  );
}

/** The details' action: deleting a downloaded model, or stopping its
    download. */
export function ModelAction({
  kind,
  label,
  onClick,
}: {
  kind: "delete" | "cancel";
  /** Its name, for a screen reader and as a tooltip. */
  label: string;
  onClick: () => void;
}) {
  return (
    <Button
      variant="ghost"
      size="none"
      aria-label={label}
      title={label}
      onClick={onClick}
      className="-me-1.5 h-7 w-7"
    >
      {kind === "delete" ? <TrashIcon size={15} /> : <XmarkIcon size={14} />}
    </Button>
  );
}

export type MeterValue = number | boolean | string;
export type Meter = {
  label: string;
  value: MeterValue;
  /** Optional hover and accessible note, e.g. estimate basis on Codex stats. */
  note?: string;
  /** When true, render string values verbatim without passing through `text`. */
  literal?: boolean;
};

/**
 * A model's strengths: a number is dots out of five, a text is shown as it
 * is, and true or false is a yes or a no. With `opens`, the meter of that
 * label opens the dropdown's third pane, on hover and on a click; Enter
 * or Space opens and closes it.
 */
export function ModelMeters({
  meters,
  text = (words) => words,
  yes,
  no,
  opens,
}: {
  meters: Meter[];
  /** The words of a label or a text value as shown, such as translated. */
  text?: (words: string) => string;
  yes: string;
  no: string;
  opens?: Extra & { label: string };
}) {
  const noteBaseId = useId();
  const uniqueNotes = Array.from(
    new Set(
      meters
        .map((meter) => meter.note)
        .filter((note): note is string => Boolean(note)),
    ),
  );
  const noteIdFor = (note?: string) => {
    if (!note) return undefined;
    const index = uniqueNotes.indexOf(note);
    return index >= 0 ? `${noteBaseId}-note-${index}` : undefined;
  };
  return (
    <div data-meters className="flex flex-col text-[13px]">
      {meters.map(({ label, value, note, literal }) => {
        const noteId = noteIdFor(note);
        const shown = (
          <>
            <span className="shrink-0 text-text-muted">{text(label)}</span>
            <span className="flex min-w-0 items-center gap-1 text-text-secondary tabular-nums">
              <MeterShown
                value={value}
                text={text}
                yes={yes}
                no={no}
                noteId={noteId}
                literal={literal}
              />
              {opens?.label === label && (
                <ChevronRightIcon
                  size={12}
                  className="shrink-0 text-text-muted"
                />
              )}
            </span>
          </>
        );
        const row =
          "-mx-1.5 flex min-h-7 items-center justify-between gap-2.5 rounded-sm px-1.5";
        return opens?.label === label ? (
          <Button
            key={label}
            variant="ghost"
            size="none"
            aria-expanded={opens.open}
            title={note}
            onPointerEnter={opens.show}
            // The pointer opened it on its way: a click keeps it open, and
            // only a key press (no click count) closes it again.
            onClick={(event) =>
              event.detail === 0 ? opens.toggle() : opens.show()
            }
            className={`${row} font-normal ${opens.open ? "bg-surface-hover" : ""}`}
          >
            {shown}
          </Button>
        ) : (
          <div key={label} title={note} className={row}>
            {shown}
          </div>
        );
      })}
      {uniqueNotes.map((note, index) => (
        <span
          key={index}
          id={`${noteBaseId}-note-${index}`}
          className="sr-only"
        >
          {note}
        </span>
      ))}
    </div>
  );
}

function MeterShown({
  value,
  text,
  yes,
  no,
  noteId,
  literal,
}: {
  value: MeterValue;
  text: (words: string) => string;
  yes: string;
  no: string;
  noteId?: string;
  literal?: boolean;
}) {
  if (typeof value === "number")
    return (
      <span
        role="img"
        aria-label={`${value}/5`}
        aria-describedby={noteId}
        className="flex gap-[3px]"
      >
        {[1, 2, 3, 4, 5].map((dot) => (
          <i
            key={dot}
            className={`h-1.5 w-1.5 rounded-full ${dot <= value ? "bg-text-primary" : "bg-border-strong"}`}
          />
        ))}
      </span>
    );
  if (value === true)
    return (
      <>
        <CheckmarkIcon size={13} className="shrink-0" />
        {yes}
      </>
    );
  if (value === false) return <span aria-label={no}>—</span>;
  const shown = literal ? value : text(value);
  return <span className="truncate">{shown}</span>;
}

/** The third pane for a speech model: the languages it knows, by name, in
    two columns. */
export function LanguageList({
  heading,
  names,
}: {
  /** Such as "30 languages". */
  heading: string;
  names: string[];
}) {
  const sorted = [...names].sort((a, b) => a.localeCompare(b));
  return (
    <>
      <h5 className="m-0 mb-2 text-eyebrow text-text-muted">{heading}</h5>
      <ul className="m-0 grid list-none grid-cols-2 gap-x-3 gap-y-0.5 p-0 text-[13px] leading-5 text-text-secondary">
        {sorted.map((name) => (
          <li key={name} className="truncate" title={name}>
            {name}
          </li>
        ))}
      </ul>
    </>
  );
}
