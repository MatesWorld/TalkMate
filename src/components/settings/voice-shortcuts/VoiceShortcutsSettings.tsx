import { useEffect, useMemo, useState } from "react";
import { useTranslation } from "react-i18next";
import { listen } from "@tauri-apps/api/event";
import { toast } from "@ui-sdk/react/toast";
import { commands, type VoiceShortcut } from "@/bindings";
import { ArrowRightIconSmall, BoltIcon, KeyboardIcon } from "../../icons/sf";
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
  mappedRowClass,
  type SortOrder,
} from "../../shared/pageChrome";
import {
  VoiceShortcutEditorDialog,
  type ShortcutExample,
} from "./VoiceShortcutEditorDialog";
import {
  VoiceShortcutPromoBanner,
  type ShortcutStarter,
} from "./VoiceShortcutPromoBanner";

const PROMO_DISMISSED_KEY = "talkmate.voiceShortcuts.promoDismissed";

/** The dialog on screen, if any. An add can carry a starter's prefill. */
type ActiveDialog =
  | { kind: "add"; starter?: ShortcutStarter }
  | { kind: "edit"; shortcut: VoiceShortcut }
  | null;

const sorted = (shortcuts: VoiceShortcut[], order: SortOrder) => {
  switch (order) {
    case "newest":
      return [...shortcuts].sort((l, r) =>
        r.createdAt.localeCompare(l.createdAt),
      );
    case "oldest":
      return [...shortcuts].sort((l, r) =>
        l.createdAt.localeCompare(r.createdAt),
      );
    case "alphabetical":
      return [...shortcuts].sort((l, r) =>
        l.abbreviation.localeCompare(r.abbreviation, undefined, {
          sensitivity: "base",
        }),
      );
  }
};

const exampleOf = (starter: ShortcutStarter): ShortcutExample => ({
  trigger: starter.abbreviation,
  spoken: starter.spokenExample,
  insertion: starter.replacement,
  inserted: starter.insertedExample,
});

// Set by the TalkMate Bar's "Add a Shortcut", which opens TalkMate on
// this page: the page opens its add dialog once mounted.
let addRequested = false;
const addListeners = new Set<() => void>();

/** Opens the add dialog on this page, now or as soon as it mounts. */
export const requestNewVoiceShortcut = () => {
  addRequested = true;
  addListeners.forEach((listener) => listener());
};

export function VoiceShortcutsSettings() {
  const { t } = useTranslation();
  const [stored, setShortcuts] = useState<VoiceShortcut[]>([]);
  // A shortcut that waits to be deleted is not shown.
  const hidden = useHiddenDeletes();
  useDeleted("shortcut", (id) =>
    setShortcuts((all) => all.filter((shortcut) => shortcut.id !== id)),
  );
  const shortcuts = useMemo(
    () =>
      stored.filter(
        (shortcut) => !hidden.has(deleteKey("shortcut", shortcut.id)),
      ),
    [stored, hidden],
  );
  const [search, setSearch] = useState("");
  const [order, setOrder] = useState<SortOrder>("newest");
  const [dialog, setDialog] = useState<ActiveDialog>(null);
  const [isPromoDismissed, setIsPromoDismissed] = useState(
    () => localStorage.getItem(PROMO_DISMISSED_KEY) === "true",
  );

  useEffect(() => {
    let request = 0;
    const load = async () => {
      const current = ++request;
      const list = await commands.getVoiceShortcuts();
      if (request === current) setShortcuts(list);
    };
    const removed = listen<string>(
      "voice-shortcut-removed",
      ({ payload: id }) => {
        setShortcuts((list) => list.filter((shortcut) => shortcut.id !== id));
        void load().catch(() => {});
      },
    );
    const synced = listen("sync-applied", () => void load().catch(() => {}));
    void load().catch((error) => toast.error(String(error)));
    return () => {
      request++;
      void removed.then((stop) => stop());
      void synced.then((stop) => stop());
    };
  }, []);

  useEffect(() => {
    const openRequested = () => {
      if (!addRequested) return;
      addRequested = false;
      setDialog({ kind: "add" });
    };
    openRequested();
    addListeners.add(openRequested);
    return () => {
      addListeners.delete(openRequested);
    };
  }, []);

  const dismissPromo = (dismissed: boolean) => {
    setIsPromoDismissed(dismissed);
    localStorage.setItem(PROMO_DISMISSED_KEY, String(dismissed));
  };

  const visible = useMemo(() => {
    const query = search.trim().toLowerCase();
    const matches = query
      ? shortcuts.filter(
          (shortcut) =>
            shortcut.abbreviation.toLowerCase().includes(query) ||
            shortcut.typedVersion?.toLowerCase().includes(query) ||
            shortcut.replacement.toLowerCase().includes(query),
        )
      : shortcuts;
    return sorted(matches, order);
  }, [shortcuts, search, order]);

  // Saves the dialog's shortcut. Returns the backend's message on rejection so
  // the editor can show it inline, or null once the shortcut is stored.
  const save = async (
    abbreviation: string,
    replacement: string,
    aliases: string[],
    typedVersion: string | null,
  ) => {
    if (!dialog) return null;
    const before = dialog.kind === "edit" ? dialog.shortcut : null;
    const phrase = abbreviation.toLowerCase();
    const typed = typedVersion ?? abbreviation;
    const key = typed.toLowerCase();
    const owner = shortcuts.find(
      (shortcut) =>
        shortcut.id !== before?.id &&
        shortcut.abbreviation.toLowerCase() !== phrase &&
        (shortcut.typedVersion ?? shortcut.abbreviation).toLowerCase() === key,
    );
    if (owner) {
      return t("talkmateUi.voiceShortcuts.editor.typedClash", {
        typed,
        phrase: owner.abbreviation,
      });
    }
    const store = () =>
      dialog.kind === "add"
        ? commands.addVoiceShortcut(
            abbreviation,
            replacement,
            aliases,
            typedVersion,
          )
        : commands.updateVoiceShortcut(
            dialog.shortcut.id,
            abbreviation,
            replacement,
            aliases,
            typedVersion,
          );
    // A shortcut that waits to be deleted goes first, so its words are free.
    // Not when only the inserted text changes: no word is taken then. If
    // that is refused all the same, the waiting ones go and it is tried again.
    const words = before?.aliases ?? [];
    const sameWords =
      before?.abbreviation === abbreviation &&
      (before.typedVersion ?? null) === typedVersion &&
      words.length === aliases.length &&
      words.every((word, index) => word === aliases[index]);
    if (!sameWords) await finishDeletes("shortcut");
    let result = await store();
    if (result.status !== "ok" && sameWords) {
      await finishDeletes("shortcut");
      result = await store();
    }
    if (result.status !== "ok") return String(result.error);

    setShortcuts(result.data);
    setDialog(null);
    toast.success(
      dialog.kind === "add"
        ? t("talkmateUi.collection.toast.added", { name: abbreviation })
        : t("talkmateUi.collection.toast.saved", { name: abbreviation }),
    );
    return null;
  };

  // The shortcut leaves the list at once, and is deleted when its toast ends.
  const remove = (shortcut: VoiceShortcut) =>
    deleteWithUndo({
      key: deleteKey("shortcut", shortcut.id),
      title: t("talkmateUi.collection.toast.deleted", {
        name: shortcut.abbreviation,
      }),
      undo: t("talkmateUi.common.undo"),
      run: async () => {
        const result = await commands.removeVoiceShortcut(shortcut.id);
        return result.status === "ok" ? null : String(result.error);
      },
    });

  return (
    <CollectionPage>
      <PageHeader
        title={t("talkmateUi.voiceShortcuts.title")}
        addLabel={t("talkmateUi.voiceShortcuts.newShortcut")}
        onAdd={() => setDialog({ kind: "add" })}
      />
      {isPromoDismissed ? (
        <div className="mt-[26px]">
          <PromoReopenChip
            label={t("talkmateUi.voiceShortcuts.promo.reopen")}
            onShow={() => dismissPromo(false)}
          />
        </div>
      ) : (
        <div className="mt-[26px]">
          <VoiceShortcutPromoBanner
            onUseStarter={(starter) => setDialog({ kind: "add", starter })}
            onHide={() => {
              dismissPromo(true);
              toast.success(t("talkmateUi.collection.promoHidden"));
            }}
          />
        </div>
      )}

      {shortcuts.length > 0 && (
        <SearchRow
          value={search}
          onChange={setSearch}
          placeholder={t("talkmateUi.voiceShortcuts.searchPlaceholder")}
          count={t("talkmateUi.voiceShortcuts.shortcuts", {
            count: visible.length,
          })}
          order={order}
          onOrderChange={setOrder}
        />
      )}
      <div className="mt-5">
        {shortcuts.length === 0 ? (
          // While the promo shows, it is the empty state.
          isPromoDismissed && (
            <EmptyState
              title={t("talkmateUi.voiceShortcuts.emptyTitle")}
              icon={BoltIcon}
            />
          )
        ) : visible.length === 0 ? (
          <EmptyState title={t("talkmateUi.voiceShortcuts.noMatchesTitle")} />
        ) : (
          <RowCard>
            {visible.map((shortcut) => (
              <CollectionRow
                key={shortcut.id}
                onOpen={() => setDialog({ kind: "edit", shortcut })}
                onDelete={() => remove(shortcut)}
              >
                <div className={mappedRowClass}>
                  <span className="flex min-w-0 items-center gap-2">
                    <span className="truncate font-medium text-text-primary">
                      {shortcut.abbreviation}
                    </span>
                    {shortcut.typedVersion && (
                      <span className="inline-flex max-w-1/2 shrink-0 items-center gap-1 rounded-xs bg-surface-raised px-1.5 py-0.5 text-small text-text-secondary">
                        <KeyboardIcon size={14} />
                        <span className="sr-only">
                          {t("talkmateUi.voiceShortcuts.editor.typeLabel")}
                        </span>
                        <span className="truncate">
                          {shortcut.typedVersion}
                        </span>
                      </span>
                    )}
                  </span>
                  <ArrowRightIconSmall className="text-text-muted rtl:-scale-x-100" />
                  <span className="truncate text-text-secondary">
                    {/* One line here, so breaks show as a mark. */}
                    <span aria-hidden="true">
                      {shortcut.replacement.trim().replace(/\s*\n\s*/g, " ↵ ")}
                    </span>
                    <span className="sr-only">{shortcut.replacement}</span>
                  </span>
                </div>
              </CollectionRow>
            ))}
          </RowCard>
        )}
      </div>

      {(dialog?.kind === "add" || dialog?.kind === "edit") && (
        <VoiceShortcutEditorDialog
          // Remounts between shortcuts so each opens with its own values.
          key={
            dialog.kind === "add"
              ? `add-${dialog.starter?.abbreviation ?? ""}`
              : dialog.shortcut.id
          }
          mode={dialog.kind}
          initialAbbreviation={
            dialog.kind === "add"
              ? (dialog.starter?.abbreviation ?? "")
              : dialog.shortcut.abbreviation
          }
          initialReplacement={
            dialog.kind === "add"
              ? (dialog.starter?.replacement ?? "")
              : dialog.shortcut.replacement
          }
          initialAliases={
            dialog.kind === "edit" ? (dialog.shortcut.aliases ?? []) : []
          }
          initialTypedVersion={
            dialog.kind === "edit" ? dialog.shortcut.typedVersion : null
          }
          example={
            dialog.kind === "add" && dialog.starter
              ? exampleOf(dialog.starter)
              : undefined
          }
          onCancel={() => setDialog(null)}
          onSave={save}
        />
      )}
    </CollectionPage>
  );
}
