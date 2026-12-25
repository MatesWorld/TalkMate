import React, { useId, useLayoutEffect, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { useTranslation } from "react-i18next";
import { ArrowTurnDownRightIcon, KeyboardIcon, MicIcon } from "../../icons/sf";
import {
  FieldLabel,
  fieldChrome,
  ModalPanel,
  ModalTitle,
  PrimaryButton,
  SecondaryButton,
} from "../../shared/dialogChrome";
import {
  EditorError,
  fieldButtonClass,
  MisspellingFields,
  MisspellingTextField,
  useMisspellings,
} from "../../shared/MisspellingFields";

/** A worked example of one shortcut: what is said, and what lands. */
export interface ShortcutExample {
  trigger: string;
  spoken: string;
  insertion: string;
  inserted: string;
}

interface VoiceShortcutEditorDialogProps {
  mode: "add" | "edit";
  initialAbbreviation: string;
  initialReplacement: string;
  initialAliases: string[];
  initialTypedVersion?: string | null;
  /** Only a starter carries an example, so only a starter shows the preview. */
  example?: ShortcutExample;
  onCancel: () => void;
  /** Saves and returns an error message, or null once the shortcut is stored. */
  onSave: (
    abbreviation: string,
    replacement: string,
    aliases: string[],
    typedVersion: string | null,
  ) => Promise<string | null>;
}

/**
 * Splits a sentence around the fragment it should mark. A fragment the
 * sentence does not contain leaves it plain rather than guessing where it went.
 */
const splitAround = (sentence: string, fragment: string) => {
  const at = sentence.indexOf(fragment);
  if (at < 0) return { before: sentence, marked: "", after: "" };
  return {
    before: sentence.slice(0, at),
    marked: fragment,
    after: sentence.slice(at + fragment.length),
  };
};

/**
 * The worked example under the editor's fields. It shows the starter's own
 * sentences, so it does not follow edits to the fields.
 */
const Preview: React.FC<{ example: ShortcutExample }> = ({ example }) => {
  const { t } = useTranslation();
  const spoken = splitAround(example.spoken, example.trigger);
  const inserted = splitAround(example.inserted, example.insertion);

  return (
    <div className="flex flex-col gap-3 rounded-lg border border-border bg-surface-sunk px-3.5 py-3">
      <span className="text-eyebrow text-text-muted">
        {t("talkmateUi.voiceShortcuts.editor.preview")}
      </span>
      <div className="grid grid-cols-[20px_minmax(0,1fr)] items-start gap-3">
        <span className="flex h-6 items-center justify-center text-text-primary">
          <MicIcon />
        </span>
        <p className="break-words text-body-sm leading-6 text-text-secondary">
          {spoken.before}
          <mark className="bg-transparent font-semibold text-text-primary">
            {spoken.marked}
          </mark>
          {spoken.after}
        </p>
      </div>
      <div className="grid grid-cols-[20px_minmax(0,1fr)] items-start gap-3">
        <span className="flex h-6 items-center justify-center text-text-muted">
          <ArrowTurnDownRightIcon />
        </span>
        <p className="break-words text-body-sm leading-6 text-text-secondary">
          {inserted.before}
          <mark className="bg-transparent font-semibold text-text-primary">
            {inserted.marked}
          </mark>
          {inserted.after}
        </p>
      </div>
    </div>
  );
};

/** Nine 24px lines and the field's 12px padding above and below. */
const MAX_FIELD_HEIGHT = 240;

export const VoiceShortcutEditorDialog: React.FC<
  VoiceShortcutEditorDialogProps
> = ({
  mode,
  initialAbbreviation,
  initialReplacement,
  initialAliases,
  initialTypedVersion,
  example,
  onCancel,
  onSave,
}) => {
  const { t } = useTranslation();
  const titleId = useId();
  const replacementId = useId();
  const replacementField = useRef<HTMLTextAreaElement>(null);
  const typedId = useId();
  const phraseInput = useRef<HTMLInputElement>(null);
  const typedInput = useRef<HTMLInputElement>(null);
  const [abbreviation, setAbbreviation] = useState(initialAbbreviation);
  const [replacement, setReplacement] = useState(initialReplacement);
  const misspellings = useMisspellings(initialAliases);
  // null hides the field. The empty string keeps it open for typing.
  const [typed, setTyped] = useState(initialTypedVersion || null);
  const [error, setError] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);

  // The field grows with its text, so no line is cut in half, then scrolls.
  // It never shrinks: the user can drag it taller.
  useLayoutEffect(() => {
    const field = replacementField.current;
    if (!field || field.scrollHeight <= field.clientHeight) return;
    const height = Math.min(field.scrollHeight, MAX_FIELD_HEIGHT);
    if (height > field.clientHeight) field.style.height = `${height}px`;
  }, [replacement]);

  const canSave = Boolean(abbreviation.trim() && replacement.trim() && !saving);
  const save = async () => {
    if (!canSave) return;
    if (misspellings.missing) {
      setError(t("talkmateUi.personalVocabulary.editor.misspellingRequired"));
      return;
    }
    setSaving(true);
    const phrase = abbreviation.trim().replace(/\s+/g, " ");
    const version = typed?.trim().replace(/\s+/g, " ");
    const typedVersion =
      version && version.toLowerCase() !== phrase.toLowerCase()
        ? version
        : null;
    try {
      setError(
        await onSave(phrase, replacement, misspellings.aliases, typedVersion),
      );
    } catch (cause) {
      setError(String(cause));
    } finally {
      setSaving(false);
    }
  };

  const addTyped = () => {
    setError(null);
    flushSync(() => setTyped(""));
    typedInput.current?.focus();
  };
  const removeTyped = () => {
    setTyped(null);
    setError(null);
    phraseInput.current?.focus();
  };
  const typeShorter = t("talkmateUi.voiceShortcuts.editor.typeShorter");
  const typeLabel = t("talkmateUi.voiceShortcuts.editor.typeLabel");

  return (
    <ModalPanel
      labelledBy={titleId}
      onDismiss={onCancel}
      width={640}
      className="gap-[18px]!"
    >
      <ModalTitle id={titleId}>
        {mode === "add"
          ? t("talkmateUi.voiceShortcuts.editor.addAction")
          : t("talkmateUi.voiceShortcuts.editor.editTitle")}
      </ModalTitle>

      <MisspellingFields
        misspellings={misspellings}
        misspellingPlaceholder={t(
          "talkmateUi.voiceShortcuts.editor.misspellingPlaceholder",
        )}
        label={
          typed === null
            ? t("talkmateUi.voiceShortcuts.editor.sayOrTypeLabel")
            : t("talkmateUi.voiceShortcuts.editor.sayLabel")
        }
        placeholder={t("talkmateUi.voiceShortcuts.editor.sayPlaceholder")}
        value={abbreviation}
        onChange={setAbbreviation}
        inputRef={phraseInput}
        // A starter comes with its phrase, so its text is next to edit.
        autoFocus={!example}
        trailing={
          typed === null &&
          abbreviation.trim() && (
            <button
              type="button"
              onClick={addTyped}
              aria-label={typeShorter}
              data-tip={typeShorter}
              className={fieldButtonClass}
            >
              <KeyboardIcon size={18} />
            </button>
          )
        }
        onEdit={() => setError(null)}
        onSubmit={save}
      />

      {typed !== null && (
        <div className="flex flex-col gap-2">
          <FieldLabel htmlFor={typedId}>{typeLabel}</FieldLabel>
          <MisspellingTextField
            id={typedId}
            inputRef={typedInput}
            label={typeLabel}
            value={typed}
            placeholder=""
            onChange={(value) => {
              setTyped(value);
              setError(null);
            }}
            onSubmit={save}
            remove={{
              label: t("talkmateUi.voiceShortcuts.editor.removeType"),
              onClick: removeTyped,
            }}
          />
        </div>
      )}

      <div className="flex flex-col gap-2">
        <FieldLabel htmlFor={replacementId}>
          {t("talkmateUi.voiceShortcuts.editor.insertLabel")}
        </FieldLabel>
        <textarea
          ref={replacementField}
          id={replacementId}
          autoFocus={Boolean(example)}
          value={replacement}
          onChange={(event) => {
            setReplacement(event.target.value);
            setError(null);
          }}
          rows={3}
          placeholder={t("talkmateUi.voiceShortcuts.editor.insertPlaceholder")}
          className={`min-h-24 resize-y p-3 text-body-sm leading-6 text-text-primary outline-none placeholder:text-text-muted ${fieldChrome}`}
        />
        <EditorError>{error}</EditorError>
      </div>

      {example && <Preview example={example} />}

      <div className="flex justify-end gap-3">
        <SecondaryButton onClick={onCancel}>
          {t("talkmateUi.common.cancel")}
        </SecondaryButton>
        <PrimaryButton onClick={save} disabled={!canSave}>
          {mode === "add"
            ? t("talkmateUi.voiceShortcuts.editor.addAction")
            : t("talkmateUi.voiceShortcuts.editor.editAction")}
        </PrimaryButton>
      </div>
    </ModalPanel>
  );
};
