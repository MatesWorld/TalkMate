import React, { useEffect, useId, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { ArrowRightIconSmall, PlusIcon, XmarkIcon } from "../icons/sf";
import { Switch } from "../ui/ToggleSwitch";
import { fieldChrome } from "./dialogChrome";

/**
 * The filled misspelling boxes as a list. A comma inside one box still
 * separates two; the backend lowercases and dedupes.
 */
export const parseMisspellings = (boxes: string[]) =>
  boxes
    .flatMap((box) => box.split(","))
    .map((misspelling) => misspelling.trim())
    .filter(Boolean);

/** Why an editor could not save. It takes no room until there is a message. */
export const EditorError: React.FC<{
  children: string | null;
  className?: string;
}> = ({ children, className = "" }) =>
  children && (
    <p
      role="alert"
      className={`break-words text-supporting text-error ${className}`}
    >
      {children}
    </p>
  );

/** The quiet 32px icon button at the end of an editor text box. */
export const fieldButtonClass =
  "me-1.5 flex size-8 shrink-0 cursor-pointer items-center justify-center rounded-md text-text-muted transition-[color,background-color,scale] duration-100 hover:bg-overlay-hover hover:text-text-primary active:scale-[0.94]";

/**
 * One editor text box. Enter calls `onSubmit`. The optional trailing
 * control acts on this field, such as adding or removing one.
 */
export const MisspellingTextField: React.FC<{
  id?: string;
  label: string;
  value: string;
  onChange: (value: string) => void;
  onSubmit: () => void;
  placeholder?: string;
  autoFocus?: boolean;
  trailing?: React.ReactNode;
  inputRef?: React.Ref<HTMLInputElement>;
  /** A trailing × that removes this field, named for screen readers. */
  remove?: { label: string; onClick: () => void };
}> = ({
  id,
  label,
  value,
  onChange,
  onSubmit,
  placeholder = label,
  autoFocus = false,
  trailing,
  inputRef,
  remove,
}) => (
  <div
    className={`flex h-11 min-w-0 shrink-0 scroll-my-1 items-center ${fieldChrome}`}
  >
    <input
      id={id}
      ref={inputRef}
      autoFocus={autoFocus}
      value={value}
      onChange={(event) => onChange(event.target.value)}
      onKeyDown={(event) => {
        // Enter also confirms an input method's composition (Japanese,
        // Chinese); WebKit reports that as key code 229.
        const { isComposing, keyCode } = event.nativeEvent;
        if (event.key !== "Enter" || isComposing || keyCode === 229) return;
        // Otherwise the same key press clicks the opener once focus returns.
        event.preventDefault();
        onSubmit();
      }}
      placeholder={placeholder}
      aria-label={label}
      className="h-full min-w-0 flex-1 bg-transparent px-3 text-body-sm text-text-primary outline-none placeholder:text-text-muted"
    />
    {trailing}
    {remove && (
      <button
        type="button"
        onClick={remove.onClick}
        aria-label={remove.label}
        className={fieldButtonClass}
      >
        <XmarkIcon />
      </button>
    )}
  </div>
);

/**
 * The misspellings an editor holds. The boxes keep their text while the switch
 * is off, but only count while it is on.
 */
export const useMisspellings = (initial: string[]) => {
  const [boxes, setBoxes] = useState(initial.length ? initial : [""]);
  const [correcting, setCorrecting] = useState(initial.length > 0);
  const aliases = correcting ? parseMisspellings(boxes) : [];
  return {
    boxes,
    setBoxes,
    correcting,
    setCorrecting,
    aliases,
    /** The switch is on, but every box is empty. */
    missing: correcting && aliases.length === 0,
  };
};

/**
 * The field a word or shortcut is spelled in, and the "Correct a misspelling"
 * switch below it. The switch splits the row into misspellings → field. The
 * field stays level with the middle of the list, so it keeps its place as
 * boxes come and go in a centred dialog. The list scrolls after four.
 */
export const MisspellingFields: React.FC<{
  misspellings: ReturnType<typeof useMisspellings>;
  /** An example misspelling of the field's own example. */
  misspellingPlaceholder: string;
  label: string;
  value: string;
  onChange: (value: string) => void;
  placeholder: string;
  autoFocus?: boolean;
  inputRef: React.RefObject<HTMLInputElement | null>;
  trailing?: React.ReactNode;
  /** Runs on every edit, so the editor can clear its message. */
  onEdit: () => void;
  onSubmit: () => void;
}> = ({
  misspellings: { boxes, setBoxes, correcting, setCorrecting },
  misspellingPlaceholder,
  label,
  value,
  onChange,
  placeholder,
  autoFocus,
  inputRef,
  trailing,
  onEdit,
  onSubmit,
}) => {
  const { t } = useTranslation();
  const fieldId = useId();
  const listId = useId();
  const switchId = useId();

  // A box added or removed, or the switch, moves focus to the field the user
  // works on next, once it has rendered.
  const inputs = useRef<(HTMLInputElement | null)[]>([]);
  const focusNext = useRef<number | "field" | null>(null);
  useEffect(() => {
    const next = focusNext.current;
    if (next === null) return;
    focusNext.current = null;
    const input = next === "field" ? inputRef.current : inputs.current[next];
    input?.focus({ preventScroll: true });
    input?.parentElement?.scrollIntoView({ block: "nearest" });
  });

  const change = (next: string[]) => {
    setBoxes(next);
    onEdit();
  };

  const addBox = () => {
    const last = boxes.length - 1;
    if (boxes[last].trim()) {
      change([...boxes, ""]);
      focusNext.current = last + 1;
    } else {
      inputs.current[last]?.focus();
    }
  };

  const removeBox = (index: number) => {
    change(boxes.filter((_, other) => other !== index));
    focusNext.current = Math.max(0, index - 1);
  };

  // The labels hang above their fields, so the fields alone set the middle.
  const labelClass =
    "absolute inset-x-0 -top-7 truncate text-caption font-medium text-text-secondary";

  return (
    <>
      <div
        className={`grid items-center gap-x-3 gap-y-2 pt-7 ${correcting ? "grid-cols-[minmax(0,1fr)_auto_minmax(0,1fr)]" : "grid-cols-[minmax(0,1fr)]"}`}
      >
        {correcting && (
          <>
            <div className="relative min-w-0">
              <span id={listId} className={labelClass}>
                {t("talkmateUi.personalVocabulary.editor.misspellingsLabel")}
              </span>
              {/* Four 44px boxes, their gaps, and room for the focus halo. */}
              <div
                role="group"
                aria-labelledby={listId}
                className="-m-1 flex max-h-[208px] flex-col gap-2 overflow-y-auto p-1"
              >
                {boxes.map((misspelling, index) => (
                  <MisspellingTextField
                    key={index}
                    label={t(
                      "talkmateUi.personalVocabulary.editor.misspellingLabel",
                    )}
                    placeholder={misspellingPlaceholder}
                    value={misspelling}
                    onChange={(value) =>
                      change(
                        boxes.map((other, at) =>
                          at === index ? value : other,
                        ),
                      )
                    }
                    onSubmit={onSubmit}
                    inputRef={(input) => {
                      inputs.current[index] = input;
                    }}
                    remove={
                      boxes.length > 1
                        ? {
                            label: misspelling.trim()
                              ? t(
                                  "talkmateUi.personalVocabulary.editor.removeNamedMisspelling",
                                  { misspelling: misspelling.trim() },
                                )
                              : t(
                                  "talkmateUi.personalVocabulary.editor.removeMisspelling",
                                ),
                            onClick: () => removeBox(index),
                          }
                        : undefined
                    }
                  />
                ))}
              </div>
            </div>
            <button
              type="button"
              onClick={addBox}
              className="col-span-full row-start-2 -ms-1.5 flex min-h-7 cursor-pointer items-center gap-1.5 justify-self-start rounded-md ps-1.5 pe-2 text-caption font-medium text-text-primary transition-[background-color,scale] duration-100 hover:bg-overlay-hover active:scale-[0.97]"
            >
              <PlusIcon />
              {t("talkmateUi.personalVocabulary.editor.addMisspelling")}
            </button>
            <ArrowRightIconSmall className="col-start-2 row-start-1 shrink-0 text-text-muted rtl:-scale-x-100" />
          </>
        )}
        <div
          className={`relative row-start-1 min-w-0 ${correcting ? "col-start-3" : ""}`}
        >
          <label htmlFor={fieldId} className={labelClass}>
            {label}
          </label>
          <MisspellingTextField
            id={fieldId}
            label={label}
            placeholder={placeholder}
            value={value}
            onChange={(next) => {
              onChange(next);
              onEdit();
            }}
            onSubmit={onSubmit}
            autoFocus={autoFocus}
            inputRef={inputRef}
            trailing={trailing}
          />
        </div>
      </div>
      <div className="flex items-center justify-between gap-4">
        <label
          htmlFor={switchId}
          className="cursor-pointer text-body-sm text-text-primary"
        >
          {t("talkmateUi.personalVocabulary.editor.misspellingToggle")}
        </label>
        <Switch
          id={switchId}
          checked={correcting}
          onChange={(checked) => {
            setCorrecting(checked);
            onEdit();
            focusNext.current = checked ? 0 : "field";
          }}
        />
      </div>
    </>
  );
};
