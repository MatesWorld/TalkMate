import React, { useId, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import {
  ModalPanel,
  ModalTitle,
  PrimaryButton,
  SecondaryButton,
} from "../../shared/dialogChrome";
import {
  EditorError,
  MisspellingFields,
  useMisspellings,
} from "../../shared/MisspellingFields";

interface VocabularyEditorDialogProps {
  mode: "add" | "edit";
  initialTerm: string;
  initialAliases: string[];
  onCancel: () => void;
  /** Saves and returns an error message, or null once the entry is stored. */
  onSave: (term: string, aliases: string[]) => Promise<string | null>;
}

/**
 * The add/edit overlay. Both modes are the same panel; only the title, the
 * primary action, and the starting values differ. Turning the switch off and
 * saving clears the entry's misspellings.
 */
export const VocabularyEditorDialog: React.FC<VocabularyEditorDialogProps> = ({
  mode,
  initialTerm,
  initialAliases,
  onCancel,
  onSave,
}) => {
  const { t } = useTranslation();
  const titleId = useId();
  const termInput = useRef<HTMLInputElement>(null);
  const [term, setTerm] = useState(initialTerm);
  const misspellings = useMisspellings(initialAliases);
  const [error, setError] = useState<string | null>(null);

  const save = async () => {
    if (misspellings.missing) {
      setError(t("talkmateUi.personalVocabulary.editor.misspellingRequired"));
    } else if (!term.trim()) {
      setError(t("talkmateUi.personalVocabulary.editor.wordRequired"));
    } else {
      setError(await onSave(term, misspellings.aliases));
    }
  };

  return (
    <ModalPanel labelledBy={titleId} onDismiss={onCancel} className="gap-5!">
      <ModalTitle id={titleId}>
        {mode === "add"
          ? t("talkmateUi.personalVocabulary.editor.addAction")
          : t("talkmateUi.personalVocabulary.editor.editTitle")}
      </ModalTitle>

      <MisspellingFields
        misspellings={misspellings}
        misspellingPlaceholder={t(
          "talkmateUi.personalVocabulary.editor.misspellingPlaceholder",
        )}
        label={t("talkmateUi.personalVocabulary.editor.termLabel")}
        placeholder={t("talkmateUi.personalVocabulary.editor.termPlaceholder")}
        value={term}
        onChange={setTerm}
        inputRef={termInput}
        autoFocus
        onEdit={() => setError(null)}
        onSubmit={save}
      />
      <EditorError className="-mt-3">{error}</EditorError>

      <div className="flex justify-end gap-3">
        <SecondaryButton onClick={onCancel}>
          {t("talkmateUi.common.cancel")}
        </SecondaryButton>
        <PrimaryButton onClick={save} disabled={!term.trim()}>
          {mode === "add"
            ? t("talkmateUi.personalVocabulary.editor.addAction")
            : t("talkmateUi.personalVocabulary.editor.editAction")}
        </PrimaryButton>
      </div>
    </ModalPanel>
  );
};
