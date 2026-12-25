import { useEffect, useMemo, useState } from "react";
import { useTranslation } from "react-i18next";
import { listen } from "@tauri-apps/api/event";
import { toast } from "@ui-sdk/react/toast";
import { commands, type PersonalVocabularyEntry } from "@/bindings";
import { BookIcon, LightbulbIcon } from "../../icons/sf";
import {
  deleteKey,
  deleteWithUndo,
  finishDeletes,
  useDeleted,
  useHiddenDeletes,
} from "../../../lib/undoDelete";
import { PromoReopenChip } from "../../shared/PromoSlab";
import {
  CollectionPage,
  CollectionRow,
  EmptyState,
  PageHeader,
  RowCard,
  SearchRow,
  type SortOrder,
} from "../../shared/pageChrome";
import { VocabularyEditorDialog } from "./VocabularyEditorDialog";
import { VocabularyPromoBanner } from "./VocabularyPromoBanner";

const PROMO_DISMISSED_KEY = "talkmate.vocabulary.promoDismissed";

/** The dialog on screen, if any: adding a term, editing one, or deleting one. */
type ActiveDialog =
  | { kind: "add"; prefill: string }
  | { kind: "edit"; entry: PersonalVocabularyEntry }
  | null;

const sorted = (entries: PersonalVocabularyEntry[], order: SortOrder) => {
  switch (order) {
    case "newest":
      return [...entries].sort((l, r) =>
        r.createdAt.localeCompare(l.createdAt),
      );
    case "oldest":
      return [...entries].sort((l, r) =>
        l.createdAt.localeCompare(r.createdAt),
      );
    case "alphabetical":
      return [...entries].sort((l, r) =>
        l.term.localeCompare(r.term, undefined, { sensitivity: "base" }),
      );
  }
};

export function PersonalVocabularySettings() {
  const { t } = useTranslation();
  const [stored, setEntries] = useState<PersonalVocabularyEntry[]>([]);
  // A word that waits to be deleted is not shown.
  const hidden = useHiddenDeletes();
  useDeleted("vocabulary", (id) =>
    setEntries((all) => all.filter((entry) => entry.id !== id)),
  );
  const entries = useMemo(
    () =>
      stored.filter((entry) => !hidden.has(deleteKey("vocabulary", entry.id))),
    [stored, hidden],
  );
  const [search, setSearch] = useState("");
  const [order, setOrder] = useState<SortOrder>("newest");
  const [dialog, setDialog] = useState<ActiveDialog>(null);
  const [isPromoDismissed, setIsPromoDismissed] = useState(
    () => localStorage.getItem(PROMO_DISMISSED_KEY) === "true",
  );

  const load = async () => {
    setEntries(await commands.getPersonalVocabulary());
  };

  useEffect(() => {
    load().catch((error) => toast.error(String(error)));
    const refresh = () => void load().catch(() => {});
    const listeners = [
      listen("sync-applied", refresh),
      listen("vocabulary-changed", refresh),
    ];
    return () => {
      for (const listener of listeners) void listener.then((stop) => stop());
    };
  }, []);

  const dismissPromo = (dismissed: boolean) => {
    setIsPromoDismissed(dismissed);
    localStorage.setItem(PROMO_DISMISSED_KEY, String(dismissed));
  };

  const visible = useMemo(() => {
    const query = search.trim().toLowerCase();
    const matches = query
      ? entries.filter((entry) =>
          [entry.term, ...(entry.aliases ?? [])].some((spelling) =>
            spelling.toLowerCase().includes(query),
          ),
        )
      : entries;
    return sorted(matches, order);
  }, [entries, search, order]);

  // Saves the dialog's term. Returns the backend's message on rejection so the
  // editor can show it inline, or null once the entry is stored.
  const save = async (term: string, aliases: string[]) => {
    if (!dialog) return null;
    const store = () =>
      dialog.kind === "add"
        ? commands.addPersonalVocabulary(term, aliases)
        : commands.updatePersonalVocabulary(dialog.entry.id, term, aliases);
    // A word that waits to be deleted goes first, so its spelling is free.
    // Not when nothing changes: no spelling is taken then. If that is
    // refused all the same, the waiting ones go and it is tried again.
    const before = dialog.kind === "edit" ? dialog.entry : null;
    const words = before?.aliases ?? [];
    const sameWords =
      before?.term === term &&
      words.length === aliases.length &&
      words.every((word, index) => word === aliases[index]);
    if (!sameWords) await finishDeletes("vocabulary");
    let result = await store();
    if (result.status !== "ok" && sameWords) {
      await finishDeletes("vocabulary");
      result = await store();
    }
    if (result.status !== "ok") return String(result.error);

    setEntries(result.data);
    setDialog(null);
    const trimmed = term.trim();
    toast.success(
      dialog.kind === "add"
        ? t("talkmateUi.collection.toast.added", { name: trimmed })
        : t("talkmateUi.collection.toast.saved", { name: trimmed }),
    );
    return null;
  };

  // The word leaves the list at once, and is deleted when its toast ends.
  const remove = (entry: PersonalVocabularyEntry) =>
    deleteWithUndo({
      key: deleteKey("vocabulary", entry.id),
      title: t("talkmateUi.collection.toast.deleted", { name: entry.term }),
      undo: t("talkmateUi.common.undo"),
      run: async () => {
        const result = await commands.removePersonalVocabulary(entry.id);
        return result.status === "ok" ? null : String(result.error);
      },
    });

  return (
    <CollectionPage>
      <PageHeader
        title={t("talkmateUi.personalVocabulary.title")}
        addLabel={t("talkmateUi.personalVocabulary.newWord")}
        onAdd={() => setDialog({ kind: "add", prefill: "" })}
      />
      {isPromoDismissed ? (
        <div className="mt-[26px]">
          <PromoReopenChip
            label={t("talkmateUi.personalVocabulary.promo.reopen")}
            onShow={() => dismissPromo(false)}
          />
        </div>
      ) : (
        <div className="mt-[26px]">
          <VocabularyPromoBanner
            onUseSuggestion={(term) =>
              setDialog({ kind: "add", prefill: term })
            }
            onHide={() => {
              dismissPromo(true);
              toast.success(t("talkmateUi.collection.promoHidden"));
            }}
          />
        </div>
      )}

      {entries.length > 0 && (
        <SearchRow
          value={search}
          onChange={setSearch}
          placeholder={t("talkmateUi.personalVocabulary.searchPlaceholder")}
          count={t("talkmateUi.personalVocabulary.terms", {
            count: visible.length,
          })}
          order={order}
          onOrderChange={setOrder}
        />
      )}
      <div className="mt-5">
        {visible.length === 0 ? (
          search.trim() ? (
            <EmptyState title={t("talkmateUi.personalVocabulary.noMatches")} />
          ) : (
            // While the promo shows, it is the empty state.
            isPromoDismissed && (
              <EmptyState
                title={t("talkmateUi.personalVocabulary.empty")}
                icon={BookIcon}
              />
            )
          )
        ) : (
          <RowCard>
            {visible.map((entry) => (
              <CollectionRow
                key={entry.id}
                onOpen={() => setDialog({ kind: "edit", entry })}
                onDelete={() => remove(entry)}
              >
                <div className="min-w-0 flex-1 break-words py-2.5">
                  <p className="text-body-sm font-medium text-text-primary">
                    {entry.term}
                  </p>
                  {!!entry.aliases?.length && (
                    <p className="text-supporting text-text-muted">
                      {entry.aliases.join(", ")}
                    </p>
                  )}
                </div>
                {entry.addedFromSuggestion ? (
                  <span
                    data-tip={t("talkmateUi.personalVocabulary.suggestedBadge")}
                    aria-label={t(
                      "talkmateUi.personalVocabulary.suggestedBadge",
                    )}
                    className="flex h-7 w-7 shrink-0 items-center justify-center text-text-muted"
                  >
                    <LightbulbIcon />
                  </span>
                ) : (
                  <span className="h-7 w-7 shrink-0" />
                )}
              </CollectionRow>
            ))}
          </RowCard>
        )}
      </div>

      {(dialog?.kind === "add" || dialog?.kind === "edit") && (
        <VocabularyEditorDialog
          // Remounts between entries so each opens with its own values.
          key={dialog.kind === "add" ? "add" : dialog.entry.id}
          mode={dialog.kind}
          initialTerm={
            dialog.kind === "add" ? dialog.prefill : dialog.entry.term
          }
          initialAliases={
            dialog.kind === "add" ? [] : (dialog.entry.aliases ?? [])
          }
          onCancel={() => setDialog(null)}
          onSave={save}
        />
      )}
    </CollectionPage>
  );
}
