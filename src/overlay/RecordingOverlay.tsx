import { emit, listen } from "@tauri-apps/api/event";
import { type as osType } from "@tauri-apps/plugin-os";
import React, { useEffect, useRef, useState } from "react";
import { Trans, useTranslation } from "react-i18next";
import "./RecordingOverlay.css";
import { useAudioWaveform } from "@/components/ui/AudioWaveform";
import { useDictationOrb } from "@/components/ui/DictationOrb";
import {
  commands,
  type AddedMisspelling,
  type DictationIndicator,
  type OverlayPosition,
  type Screenshot,
  type WriteCard,
  type WriteInsertion,
} from "@/bindings";
import { copyDictation, dictationHtml } from "@/lib/screenshots";
import { FadingScroll } from "./FadingScroll";
import { FallbackScreenshots, MarkedText } from "./FallbackScreenshots";
import i18n, { applyLanguage } from "@/i18n";
import { getLanguageDirection } from "@/lib/utils/rtl";
import { applyTheme } from "@/lib/utils/theme";
import { BrandMark } from "@/components/icons/TalkMateLogo";
import { OverlayToast } from "./OverlayToast";
import { StitchLoader } from "./StitchLoader";
import { TalkMateBar, type BarPoint } from "./TalkMateBar";
import { WriteForMeCard } from "./WriteForMeCard";
import {
  DictationCapsule,
  LiveTranscriptCard,
  type LiveTranscript,
} from "./Capsule";
import {
  FallbackCheckmarkIcon,
  FallbackXmarkIcon,
} from "@/components/icons/sf";

type OverlayState =
  | "recording"
  | "transcribing"
  | "processing"
  | "models_preparing"
  | "models_ready"
  | "models_failed"
  | "transcription_failure"
  | "copy_fallback"
  | "vocabulary_suggestion"
  | "took_over"
  | "write";

interface TranscriptionFailure {
  recording_saved: boolean;
}

/** What Copy puts on the clipboard: the whole text and every screenshot,
    even after a paste stopped partway. */
interface CopyFallbackContent {
  text: string;
  /** The dictation's screenshots, in number order. */
  screenshots: Screenshot[];
}

interface VocabularySuggestion {
  heardText: string;
  term: string;
  kind: "new_term" | "new_alias";
}

interface VocabularyBatch {
  learned: { id: string; term: string }[];
  misspellings: AddedMisspelling[];
  suggestions: VocabularySuggestion[];
}

/** One toast. New words share theirs; everything else has its own. */
type VocabularyCard =
  | VocabularySuggestion
  | { kind: "learned"; words: VocabularyBatch["learned"] }
  | { kind: "misspelling"; added: AddedMisspelling };

// Copy Fallback Modal timing (native parity): auto-dismiss after 7.5s, or 0.6s
// after Copy or the save shortcut. The close button's ring fills over the
// remaining time.
const FALLBACK_DISMISS_MS = 7500;
const FALLBACK_COPIED_DISMISS_MS = 600;
const PRESENTATION_FADE_MS = 180;
const TOOK_OVER_DISMISS_MS = 4000;
/** The modal's save and copy chords, announced to assistive tech: Cmd on
    macOS, Ctrl on Windows (see shortcut/mod.rs). Linux registers no chords. */
const modalChords = () => {
  const os = osType();
  if (os === "macos") return { save: "Meta+S", copy: "Meta+C" };
  if (os === "windows") return { save: "Control+S", copy: "Control+C" };
  return null;
};

const COPY_LABEL_KEYS = {
  idle: "talkmateUi.common.copy",
  copied: "talkmateUi.fallback.copied",
  failed: "talkmateUi.fallback.copyFailed",
} as const;
const RING_R = 11; // countdown ring radius inside the 26px close button

/**
 * The request typed in the editor with the words heard so far where they
 * will go: at its caret, in place of what was selected. Until words are
 * heard, the request shows as typed. The spacing is close to the final
 * one, which the backend decides (`with_words` in write.rs).
 */
function insertedPreview(
  { before, selected, after }: WriteInsertion,
  heard: LiveTranscript | null,
): LiveTranscript {
  const settled = (heard?.settled ?? "").trimStart();
  const tentative = settled
    ? (heard?.tentative ?? "")
    : (heard?.tentative ?? "").trimStart();
  const said = settled + tentative;
  if (!said.trim()) {
    // Keep the insertion point in view even with live transcription off.
    return { settled: before, tentative: "", rest: selected + after };
  }
  const lead =
    before && !/[\s([{]$/u.test(before) && !/^[)\]}.,!?:;]/u.test(said)
      ? " "
      : "";
  const trail =
    after && !/\s$/u.test(said) && !/^[\s)\]}.,!?:;]/u.test(after) ? " " : "";
  return {
    settled: before + lead + settled,
    tentative: settled ? tentative : lead + tentative,
    rest: trail + after,
  };
}

/** What a vocabulary toast says, its words bold and in quotes. */
const VocabularyText: React.FC<{ card: VocabularyCard }> = ({ card }) => {
  const { t } = useTranslation();
  if (card.kind === "learned") {
    const parts = new Intl.ListFormat(i18n.language, {
      type: "conjunction",
    }).formatToParts(card.words.map(({ term }) => term));
    const words = parts.map(({ type, value }, index) =>
      type === "element" ? (
        <b key={index} dir="auto">
          {t("talkmateUi.suggestion.quoted", { word: value })}
        </b>
      ) : (
        <React.Fragment key={index}>{value}</React.Fragment>
      ),
    );
    return (
      <Trans
        i18nKey="talkmateUi.suggestion.wordsAdded"
        components={{ words: <>{words}</> }}
      />
    );
  }
  const [key, values] =
    card.kind === "misspelling"
      ? ([
          "talkmateUi.suggestion.misspellingAdded",
          { misspelling: card.added.misspelling, term: card.added.term },
        ] as const)
      : ([
          card.kind === "new_alias"
            ? "talkmateUi.suggestion.alias"
            : "talkmateUi.suggestion.title",
          { heardText: card.heardText, term: card.term },
        ] as const);
  return (
    <Trans i18nKey={key} values={values} components={{ b: <b dir="auto" /> }} />
  );
};

const RecordingOverlay: React.FC = () => {
  const { t } = useTranslation();
  const [isVisible, setIsVisible] = useState(false);
  // macOS and Windows keep the overlay window transparent between dictations
  // ("parked"). The resting capsule is drawn into it then, so a hotkey press
  // only has to make the window opaque (see park_overlay in overlay.rs).
  const [parked, setParked] = useState(false);
  // At rest, the overlay may show the TalkMate Bar instead. Bumped on every
  // rest, so the bar starts closed and reveals again.
  const [bar, setBar] = useState(false);
  const [rests, setRests] = useState(0);
  // Where the backend's cursor watcher sees the cursor over the bar (null
  // once it leaves), undefined until it speaks (Linux has none).
  const [barPointer, setBarPointer] = useState<BarPoint | null | undefined>(
    undefined,
  );
  // Bumped on every show, so a presentation shown again reveals again.
  const [shows, setShows] = useState(0);
  const [isPresentationExiting, setIsPresentationExiting] = useState(false);
  const [state, setState] = useState<OverlayState>("recording");
  const stateRef = useRef<OverlayState>("recording");
  const presentationGeneration = useRef(0);
  const settingsSync = useRef<Promise<void> | null>(null);
  const presentationHideTimerRef = useRef<ReturnType<typeof setTimeout> | null>(
    null,
  );
  // The screen edge the TalkMate Bar rests against. The capsule and the
  // cards always show at the bottom (overlay_side in overlay.rs).
  const [position, setPosition] = useState<OverlayPosition>("bottom");
  // The capsule shows the orb or the waveform pill, and with live
  // transcription a transcript card beneath it.
  const [indicator, setIndicator] = useState<DictationIndicator>("orb");
  const [live, setLive] = useState(false);
  const [transcript, setTranscript] = useState<LiveTranscript | null>(null);
  // Capsule controls (cancel + accept) show while the recording is hands-free:
  // started by a toggle shortcut, or a hold that was double-tap latched. The
  // backend decides, since only it knows which shortcut started the recording.
  const [latched, setLatched] = useState(false);
  const [copyFallback, setCopyFallback] = useState<CopyFallbackContent | null>(
    null,
  );
  const copyFallbackRef = useRef<CopyFallbackContent | null>(null);
  // The modal's rich text, made as it shows so Copy is instant.
  const copyFallbackHtml = useRef<Promise<string> | undefined>(undefined);
  // Where the pointer is on the modal's card (the backend watches it).
  const [modalPointer, setModalPointer] = useState<{
    x: number;
    y: number;
  } | null>(null);
  const copyFallbackShowReadyRef = useRef(false);
  const [transcriptionFailure, setTranscriptionFailure] =
    useState<TranscriptionFailure | null>(null);
  // Try again is on its way.
  const [retrying, setRetrying] = useState(false);
  // The paired computer this one took over from.
  const [awayComputer, setAwayComputer] = useState<string | null>();
  const [cards, setCards] = useState<VocabularyCard[]>([]);
  const suggestion = cards[0];
  const [savingWord, setSavingWord] = useState(false);
  const [wordError, setWordError] = useState(false);
  // Write for me: what the backend holds (write.rs). It listens and writes
  // in the Dictation Capsule's place, then shows its result as a card.
  const [writeCard, setWriteCard] = useState<WriteCard | null>(null);
  const writeCardRef = useRef<WriteCard | null>(null);
  // The request typed in the editor that dictated words go into, kept
  // while they are transcribed.
  const [addsTo, setAddsTo] = useState<WriteInsertion | null>(null);
  const modal = state === "copy_fallback" ? copyFallback : null;

  const direction = getLanguageDirection(i18n.language);

  const working = state === "transcribing" || state === "processing";
  const showingCapsule = state === "recording" || working;
  const writeHears = state === "write" && writeCard?.kind === "listening";
  const writeWorks = state === "write" && writeCard?.kind === "working";
  // A spoken request is transcribed and cleaned first, as a dictation is,
  // and the indicator works as it does then. Once the request is known,
  // the model writes: the indicator rests and the capsule pulses slowly
  // (`.cap.write-working`).
  const writeTranscribes =
    writeWorks && writeCard?.kind === "working" && !writeCard.request;
  const writeWrites = writeWorks && !writeTranscribes;
  const writeCapsule = writeHears || writeWorks;
  const processing = working || writeTranscribes;
  const waveform = useAudioWaveform(
    isVisible && (showingCapsule || writeCapsule) && indicator === "capsule",
    processing ? "processing" : writeWrites ? "resting" : "listening",
  );
  const orb = useDictationOrb(
    isVisible &&
      (showingCapsule || writeHears || writeTranscribes) &&
      indicator === "orb",
    processing,
  );

  // Copy Fallback Modal: whether Copy has flipped to "Copied" (or "Couldn't
  // copy"), and the auto-dismiss countdown state (elapsed/total ms, paused
  // while hovered).
  const [copyState, setCopyState] =
    useState<keyof typeof COPY_LABEL_KEYS>("idle");
  const [isCloseHovered, setIsCloseHovered] = useState(false);
  const ringRef = useRef<SVGCircleElement>(null);
  // Unpaused elapsed time, and the elapsed value at which to dismiss. The ring
  // always fills over the full FALLBACK_DISMISS_MS (so it never visually jumps);
  // Copy only moves the dismiss threshold in, letting the panel close early while
  // the ring keeps its steady rate — matching native.
  const dismissElapsedRef = useRef(0);
  const dismissAtRef = useRef(FALLBACK_DISMISS_MS);
  const fallbackHoveredRef = useRef(false);
  // A screenshot dragged out of the card pauses the countdown until the
  // drag ends, also once the pointer has left the card.
  const fallbackDraggingRef = useRef(false);
  // Set once Copy or Save runs: the countdown then advances regardless of
  // hover so the panel still closes ~0.6s later even though the cursor sits on
  // the button.
  const copyDismissingRef = useRef(false);
  const cardRef = useRef<HTMLDivElement>(null);
  const closeRef = useRef<HTMLButtonElement>(null);

  // Explicit dismissal cancels the operation. After copying Screenshots,
  // the timer only closes the panel: Paste may already be in progress.
  const dismissCopyFallback = () => {
    void commands.cancelOperation();
  };

  const closeCopyFallback = async () => {
    try {
      await commands.performAlignmentHaptic();
    } finally {
      dismissCopyFallback();
    }
  };

  // Close ~0.6s after Copy or a save without touching the ring's fill rate, so
  // the ring keeps moving smoothly and the panel simply closes early (native
  // behavior). Force the countdown to keep advancing even though the cursor is
  // over the card (hover would otherwise pause it and block the auto-close).
  const dismissSoon = () => {
    if (copyDismissingRef.current) return;
    copyDismissingRef.current = true;
    dismissAtRef.current =
      dismissElapsedRef.current + FALLBACK_COPIED_DISMISS_MS;
  };

  // Each fires once per modal appearance (pointerdown, click, and the chord
  // all route here). They read refs only, so the mount-time event listeners
  // below can call them safely.
  const copyFiredRef = useRef(false);
  const saveFiredRef = useRef(false);

  const copyFallbackText = async () => {
    const content = copyFallbackRef.current;
    if (copyFiredRef.current || !content) return;
    copyFiredRef.current = true;
    // Use Tauri's clipboard command because the native-style panel deliberately
    // never becomes the key window. The browser clipboard API rejects in that
    // state even though the user clicked the button.
    try {
      await copyDictation(
        content.text,
        content.screenshots,
        copyFallbackHtml.current,
      );
    } catch {
      if (copyFallbackRef.current === content) {
        setCopyState("failed");
        copyFiredRef.current = false;
        // A retry reads the screenshots again.
        copyFallbackHtml.current = undefined;
      }
      return;
    }
    if (copyFallbackRef.current !== content) return;
    setCopyState("copied");
    dismissSoon();
  };

  // The save shortcut. A toast says how it went; the modal closes once the
  // note exists. A failed save keeps the modal open (and the text copyable)
  // so nothing is lost.
  const saveFallbackToNotes = async () => {
    const content = copyFallbackRef.current;
    if (saveFiredRef.current || !content) return;
    saveFiredRef.current = true;
    const result = await commands
      .saveDictationToNotes(
        content.text,
        content.screenshots.map((shot) => shot.id),
      )
      .catch(() => null);
    const saved = result?.status === "ok";
    void emit("saved-to-notes", saved);
    // A newer modal may have replaced this one while the save ran.
    if (copyFallbackRef.current !== content) return;
    if (saved) dismissSoon();
    else saveFiredRef.current = false;
  };

  // A new request starts with an empty transcript and a resting indicator.
  // Listening shows again as the field is read, and keeps what was heard.
  // Words arrive only once the request is heard speaking: anything before
  // that came from an earlier recording. A dictation that became a request
  // arrives already speaking, and keeps its words.
  const showWriteCard = (card: WriteCard) => {
    const previous = writeCardRef.current;
    if (card.kind === "listening") setAddsTo(card.adds_to);
    else if (card.kind !== "working") setAddsTo(null);
    if (
      card.kind === "listening" &&
      previous?.kind !== "listening" &&
      !card.speaking
    ) {
      waveform.reset();
      orb.reset();
      setTranscript(null);
    } else if (
      card.kind === "listening" &&
      card.speaking &&
      previous?.kind === "listening" &&
      !previous.speaking
    ) {
      setTranscript(null);
    }
    writeCardRef.current = card;
    setWriteCard(card);
  };

  // One fresh snapshot supplies appearance and layout when the webview wakes.
  // A pushed show and visibility hydration can share the same in-flight read.
  const syncSettings = () => {
    if (settingsSync.current) return settingsSync.current;
    settingsSync.current = (async () => {
      try {
        const settings = await commands.getAppSettings();
        if (settings.status !== "ok") return;
        applyTheme(settings.data.theme ?? "system");
        setPosition(settings.data.overlay_position ?? "bottom");
        setIndicator(settings.data.dictation_indicator ?? "orb");
        setLive(settings.data.live_transcription ?? false);
        await applyLanguage(settings.data.app_language);
      } catch {
        // Keep the previous/default appearance if settings cannot be read.
      } finally {
        settingsSync.current = null;
      }
    })();
    return settingsSync.current;
  };

  useEffect(() => {
    let cleanup: (() => void) | undefined;
    let disposed = false;
    let hydrationRequest = 0;

    // A waking window may learn about the next request by reading native
    // state instead of receiving show-overlay. Both must stop the old fade.
    const cancelPendingHide = () => {
      if (presentationHideTimerRef.current) {
        clearTimeout(presentationHideTimerRef.current);
        presentationHideTimerRef.current = null;
      }
      setIsPresentationExiting(false);
    };
    const park = (asBar: boolean) => {
      ++presentationGeneration.current;
      cancelPendingHide();
      setIsVisible(false);
      setLatched(false);
      waveform.reset();
      orb.reset();
      setTranscript(null);
      stateRef.current = "recording";
      setState("recording");
      setParked(true);
      setBar(asBar);
      setRests((count) => count + 1);
      // Parking follows a change of place or style, so the resting capsule
      // is drawn with the current one.
      void syncSettings();
    };

    // A hidden webview can miss pushed events. Read after subscribing and on
    // every wake, so the first hotkey press is enough to display current state.
    const hydrateFromBackend = async () => {
      const request = ++hydrationRequest;
      const generation = presentationGeneration.current;
      try {
        const h = await commands.getOverlayState();
        if (
          disposed ||
          request !== hydrationRequest ||
          generation !== presentationGeneration.current
        )
          return;
        // These states need no separate payload. Copy and recovery cards do.
        if (
          h.visible &&
          (h.state === "recording" ||
            h.state === "transcribing" ||
            h.state === "processing" ||
            h.state === "models_preparing" ||
            h.state === "models_ready" ||
            h.state === "models_failed" ||
            h.state === "took_over")
        ) {
          cancelPendingHide();
          setParked(false);
          setLatched(h.latched);
          stateRef.current = h.state;
          setState(h.state);
          setIsVisible(true);
          void syncSettings();
        } else if (h.visible && h.state === "write") {
          const card = await commands.getWriteCard();
          if (
            disposed ||
            !card ||
            request !== hydrationRequest ||
            generation !== presentationGeneration.current
          )
            return;
          cancelPendingHide();
          setParked(false);
          showWriteCard(card);
          stateRef.current = "write";
          setState("write");
          setIsVisible(true);
          void syncSettings();
        } else if (!h.visible && (h.parked || h.bar)) {
          park(h.bar);
        }
      } catch {
        // If the pull fails, the pushed event path still applies.
      }
    };
    const onVisibilityChange = () => {
      if (document.visibilityState === "visible") void hydrateFromBackend();
    };
    document.addEventListener("visibilitychange", onVisibilityChange);
    // Warm appearance settings while hidden; refreshing them must never hold
    // up the first visible frame of a hotkey response.
    void syncSettings();

    const setupEventListeners = async () => {
      const unlistenShow = await listen("show-overlay", (event) => {
        if (disposed) return;
        ++presentationGeneration.current;
        const overlayState = event.payload as OverlayState;
        cancelPendingHide();
        setParked(false);
        setBarPointer(undefined);
        setShows((count) => count + 1);
        setIsCloseHovered(false);
        stateRef.current = overlayState;
        setState(overlayState);
        setRetrying(false);
        if (overlayState !== "vocabulary_suggestion") setCards([]);
        if (overlayState === "transcription_failure")
          setTranscriptionFailure(null);
        if (overlayState === "copy_fallback") {
          // The backend wakes and resizes this window before sending the modal
          // payload. Keep it transparent during that short gap so the compact
          // capsule cannot flash inside the expanded window.
          copyFallbackRef.current = null;
          copyFallbackShowReadyRef.current = false;
          setCopyFallback(null);
          setIsVisible(false);
        } else {
          copyFallbackShowReadyRef.current = false;
        }
        // Reset the waveform baseline before displaying a new recording.
        if (overlayState === "recording") {
          waveform.reset();
          orb.reset();
          setTranscript(null);
        }
        // Re-apply theme + language on show: a hidden webview's JS can be
        // suspended, so a theme-changed event fired in the meantime may have
        // been missed. Re-syncing here keeps the capsule on the app's current
        // theme.
        void syncSettings();
        if (overlayState === "copy_fallback") {
          copyFallbackShowReadyRef.current = true;
          if (copyFallbackRef.current) setIsVisible(true);
        } else {
          setIsVisible(true);
        }
        // The card comes by its own event; this covers one that was missed.
        if (overlayState === "write") {
          const generation = presentationGeneration.current;
          void commands.getWriteCard().then((card) => {
            if (card && generation === presentationGeneration.current)
              showWriteCard(card);
          });
        }
      });

      const unlistenHide = await listen("hide-overlay", () => {
        presentationGeneration.current++;
        copyFallbackShowReadyRef.current = false;
        setParked(false);
        setLatched(false);
        waveform.reset();
        orb.reset();
        setTranscript(null);
        if (
          stateRef.current === "copy_fallback" ||
          stateRef.current === "transcription_failure" ||
          stateRef.current === "vocabulary_suggestion" ||
          stateRef.current === "took_over" ||
          stateRef.current === "write" ||
          stateRef.current === "models_preparing" ||
          stateRef.current === "models_ready" ||
          stateRef.current === "models_failed"
        ) {
          setIsPresentationExiting(true);
          if (presentationHideTimerRef.current)
            clearTimeout(presentationHideTimerRef.current);
          presentationHideTimerRef.current = setTimeout(() => {
            presentationHideTimerRef.current = null;
            setIsVisible(false);
            setIsPresentationExiting(false);
            writeCardRef.current = null;
            setWriteCard(null);
          }, PRESENTATION_FADE_MS);
        } else {
          setIsVisible(false);
        }
      });

      const unlistenParked = await listen<boolean>(
        "overlay-parked",
        (event) => {
          if (!disposed) park(event.payload);
        },
      );
      const unlistenBarPointer = await listen<BarPoint | null>(
        "bar-pointer",
        (event) => setBarPointer(event.payload),
      );

      const unlistenLatched = await listen<boolean>(
        "overlay-latched",
        (event) => setLatched(event.payload),
      );

      // The non-activating overlay panel doesn't deliver hover events to the
      // webview, so the Copy Fallback Modal's countdown pause is driven by a
      // backend cursor watcher instead of DOM mouseenter/leave.
      const unlistenModalHover = await listen<boolean>(
        "modal-hover",
        (event) => (fallbackHoveredRef.current = event.payload),
      );
      const unlistenModalCloseHover = await listen<boolean>(
        "modal-close-hover",
        (event) => setIsCloseHovered(event.payload),
      );
      const unlistenModalPointer = await listen<[number, number] | null>(
        "modal-pointer",
        ({ payload }) =>
          setModalPointer(payload && { x: payload[0], y: payload[1] }),
      );

      const unlistenLevel = await listen<number[]>("mic-level", (event) => {
        waveform.update(event.payload || []);
        orb.update(event.payload || []);
      });
      const unlistenTranscript = await listen<LiveTranscript>(
        "live-transcript",
        (event) => {
          // A request shows words only once it is heard speaking.
          const card = writeCardRef.current;
          if (
            stateRef.current === "write" &&
            card?.kind === "listening" &&
            !card.speaking
          )
            return;
          setTranscript(event.payload);
        },
      );
      const unlistenLayout = await listen("capsule-layout-changed", () => {
        void syncSettings();
      });

      const unlistenFallback = await listen<CopyFallbackContent>(
        "copy-fallback",
        (event) => {
          const content = {
            text: event.payload.text,
            screenshots: event.payload.screenshots ?? [],
          };
          copyFallbackRef.current = content;
          const shots = content.screenshots;
          copyFallbackHtml.current = shots.length
            ? dictationHtml(content.text, shots)
            : undefined;
          // A failure shows when Copy is pressed, from copyDictation.
          copyFallbackHtml.current?.catch(() => {});
          setCopyFallback(content);
          if (
            stateRef.current === "copy_fallback" &&
            copyFallbackShowReadyRef.current
          )
            setIsVisible(true);
        },
      );
      // The copy and save chords (Cmd+C / Ctrl+C, Cmd+S / Ctrl+S) are armed
      // only while the modal shows; they behave exactly like the buttons.
      const unlistenFallbackCopy = await listen("copy-fallback-copy", () => {
        if (stateRef.current === "copy_fallback") void copyFallbackText();
      });
      const unlistenFallbackSave = await listen("copy-fallback-save", () => {
        if (stateRef.current === "copy_fallback") void saveFallbackToNotes();
      });
      const unlistenTranscriptionFailure = await listen<TranscriptionFailure>(
        "transcription-failure",
        (event) => {
          setTranscriptionFailure(event.payload);
          setRetrying(false);
        },
      );
      const unlistenWriteCard = await listen<WriteCard | null>(
        "write-card",
        (event) => {
          if (event.payload) showWriteCard(event.payload);
        },
      );
      const unlistenSuggestion = await listen<VocabularyBatch>(
        "vocabulary-suggestion",
        ({ payload: { learned, misspellings, suggestions } }) => {
          setWordError(false);
          setSavingWord(false);
          setCards([
            ...(learned.length
              ? [{ kind: "learned" as const, words: learned }]
              : []),
            ...misspellings.map((added) => ({
              kind: "misspelling" as const,
              added,
            })),
            ...suggestions,
          ]);
        },
      );

      const dispose = () => {
        unlistenShow();
        unlistenHide();
        unlistenParked();
        unlistenBarPointer();
        unlistenLatched();
        unlistenModalHover();
        unlistenModalCloseHover();
        unlistenModalPointer();
        unlistenLevel();
        unlistenTranscript();
        unlistenLayout();
        unlistenFallback();
        unlistenFallbackCopy();
        unlistenFallbackSave();
        unlistenTranscriptionFailure();
        unlistenWriteCard();
        unlistenSuggestion();
      };
      if (disposed) dispose();
      else {
        cleanup = dispose;
        await hydrateFromBackend();
      }
    };

    void setupEventListeners();
    return () => {
      disposed = true;
      document.removeEventListener("visibilitychange", onVisibilityChange);
      cleanup?.();
    };
  }, []);

  useEffect(
    () => () => {
      if (presentationHideTimerRef.current)
        clearTimeout(presentationHideTimerRef.current);
    },
    [],
  );

  const handleWord = React.useCallback(
    async (action: "accept" | "dismissed" | "ignored" | "undo") => {
      if (!suggestion || savingWord) return;
      const generation = presentationGeneration.current;
      setSavingWord(true);
      setWordError(false);
      try {
        if (suggestion.kind === "learned") {
          if (action === "undo") {
            const result = await commands.undoVocabularyLearning(
              suggestion.words.map((w) => w.id),
            );
            if (result.status === "error") throw new Error(result.error);
          }
        } else if (suggestion.kind === "misspelling") {
          if (action === "undo") {
            const result = await commands.undoLearnedMisspelling(
              suggestion.added,
            );
            if (result.status === "error") throw new Error(result.error);
          }
        } else {
          const { heardText, term, kind } = suggestion;
          // Left alone, the toast goes even if that is not noted.
          const result =
            action === "accept"
              ? await commands.acceptVocabularySuggestion(heardText, term, kind)
              : await commands.recordVocabularySuggestionOutcome(
                  heardText,
                  term,
                  action,
                );
          if (result.status === "error" && action !== "ignored")
            throw new Error(result.error);
        }
        if (generation !== presentationGeneration.current) return;
        setCards(cards.slice(1));
        if (cards.length === 1) {
          setIsVisible(false);
          await commands.dismissOverlayPresentation();
        }
      } catch {
        if (generation === presentationGeneration.current) setWordError(true);
      } finally {
        setSavingWord(false);
      }
    },
    [cards, suggestion, savingWord],
  );

  useEffect(() => {
    if (state !== "took_over" || !isVisible) return;
    let current = true;
    setAwayComputer(undefined);
    void commands
      .getUnavailableComputer()
      .catch(() => null)
      .then((name) => {
        if (current) setAwayComputer(name);
      });
    return () => {
      current = false;
    };
  }, [state, isVisible, shows]);

  // The notice that this computer took over from the paired one goes by
  // itself; the next dictation replaces it sooner.
  useEffect(() => {
    if (state !== "took_over" || !isVisible) return;
    const timeout = setTimeout(
      () => void commands.dismissOverlayPresentation(),
      TOOK_OVER_DISMISS_MS,
    );
    return () => clearTimeout(timeout);
  }, [state, isVisible, shows]);

  // Copy Fallback Modal countdown: arm Escape-to-dismiss and the copy and
  // save chords on appear, then fill the close-button ring over the auto-dismiss window,
  // pausing while hovered, and dismiss when it completes. Mirrors the native
  // CountdownProgress.
  useEffect(() => {
    if (!isVisible || !modal || isPresentationExiting) return;
    copyFallbackRef.current = modal;
    void commands.armCopyFallbackShortcuts();
    setCopyState("idle");
    copyFiredRef.current = false;
    saveFiredRef.current = false;
    copyDismissingRef.current = false;
    dismissElapsedRef.current = 0;
    dismissAtRef.current = FALLBACK_DISMISS_MS;
    const circumference = 2 * Math.PI * RING_R;
    let raf = 0;
    let last = performance.now();
    const tick = (now: number) => {
      const dt = now - last;
      last = now;
      if (
        copyDismissingRef.current ||
        (!copyFiredRef.current &&
          !fallbackHoveredRef.current &&
          !fallbackDraggingRef.current)
      )
        dismissElapsedRef.current += dt;
      // Ring fills over the full window at a steady rate (never jumps).
      const fraction = Math.min(
        1,
        dismissElapsedRef.current / FALLBACK_DISMISS_MS,
      );
      if (ringRef.current) {
        ringRef.current.style.strokeDashoffset = `${circumference * (1 - fraction)}`;
      }
      // Dismiss when the (possibly Copy-shortened) threshold is reached.
      if (dismissElapsedRef.current >= dismissAtRef.current) {
        if (
          copyDismissingRef.current &&
          copyFiredRef.current &&
          modal.screenshots.length
        ) {
          void commands.dismissOverlayPresentation();
        } else {
          dismissCopyFallback();
        }
        return;
      }
      raf = requestAnimationFrame(tick);
    };
    raf = requestAnimationFrame(tick);
    return () => {
      cancelAnimationFrame(raf);
      if (copyFallbackRef.current === modal) copyFallbackRef.current = null;
    };
  }, [isVisible, modal, isPresentationExiting]);

  // Report the visible card's rect (viewport CSS px = window-relative points) to
  // the backend hover watcher so it pauses the countdown only over the card, not
  // the larger transparent window. Re-measures on size changes (theme/font).
  useEffect(() => {
    if (!isVisible || !modal) return;
    const card = cardRef.current;
    const close = closeRef.current;
    if (!card || !close) return;
    const report = () => {
      const r = card.getBoundingClientRect();
      const closeRect = close.getBoundingClientRect();
      void commands.setModalHoverRect(
        r.left,
        r.top,
        r.width,
        r.height,
        closeRect.left,
        closeRect.top,
        closeRect.width,
        closeRect.height,
      );
    };
    report();
    // getBoundingClientRect reflects the live transform, so the first measure
    // lands mid pop-in (scale 0.92) and reads small. Re-measure once the pop
    // settles, and on any later size change (theme/font).
    const observer = new ResizeObserver(report);
    observer.observe(card);
    card.addEventListener("animationend", report);
    return () => {
      observer.disconnect();
      card.removeEventListener("animationend", report);
    };
  }, [isVisible, modal]);

  // Presentations reveal their window once drawn. On macOS and Windows the
  // parked window stays transparent until then, so the pre-drawn capsule
  // never flashes inside them; on Linux it is already shown. The capsule's
  // window is shown already, except after a TalkMate Bar at another edge:
  // then it waits for this too (show_overlay_state_on_main in overlay.rs).
  const capsuleAfterBarElsewhere =
    bar &&
    position !== "bottom" &&
    (state === "recording" ||
      state === "transcribing" ||
      state === "processing");
  const presentationDrawn =
    isVisible &&
    (capsuleAfterBarElsewhere ||
      (state === "copy_fallback" && copyFallback !== null) ||
      (state === "transcription_failure" && transcriptionFailure !== null) ||
      (state === "vocabulary_suggestion" && !!suggestion) ||
      (state === "write" && writeCard !== null) ||
      (state === "took_over" && awayComputer !== undefined) ||
      state === "models_preparing" ||
      state === "models_ready" ||
      state === "models_failed");
  useEffect(() => {
    if (!presentationDrawn) return;
    // The second frame callback runs after the presentation's first paint.
    let frame = requestAnimationFrame(() => {
      frame = requestAnimationFrame(() => void commands.revealOverlay(false));
    });
    return () => cancelAnimationFrame(frame);
  }, [presentationDrawn, state, shows]);

  // Escape closes a failure toast.
  const failureToast =
    presentationDrawn &&
    (state === "transcription_failure" || state === "models_failed");
  useEffect(() => {
    if (!failureToast) return;
    // After its first paint, by when the dictation that failed has given
    // Escape back.
    let frame = requestAnimationFrame(() => {
      frame = requestAnimationFrame(
        () => void commands.armFailureToastShortcut(),
      );
    });
    return () => cancelAnimationFrame(frame);
  }, [failureToast, state, shows]);

  // The TalkMate Bar reveals its window once drawn, as presentations do.
  const barDrawn = parked && bar;
  useEffect(() => {
    if (!barDrawn) return;
    let frame = requestAnimationFrame(() => {
      frame = requestAnimationFrame(() => void commands.revealOverlay(true));
    });
    return () => cancelAnimationFrame(frame);
  }, [barDrawn, rests]);

  if (!isVisible && !parked) return null;

  if (barDrawn)
    return (
      <div dir={direction} className={`ov-stage ${position}`}>
        <TalkMateBar key={rests} pointer={barPointer} />
      </div>
    );

  const stageClass = `ov-stage${isPresentationExiting ? " presentation-exit" : ""}`;

  if (
    (state === "transcription_failure" && transcriptionFailure) ||
    state === "models_failed"
  ) {
    const models = state === "models_failed";
    const retry = async () => {
      const generation = presentationGeneration.current;
      setRetrying(true);
      try {
        if (models) await commands.retryDictationModels();
        else {
          const result = await commands.retryFailedDictation();
          if (result.status === "error") throw new Error(result.error);
        }
      } catch (error) {
        // Try again stays available.
        console.error("Could not try again:", error);
      } finally {
        if (generation === presentationGeneration.current) setRetrying(false);
      }
    };
    // A recording that could not be saved is only here, so its toast stays.
    const leaves = models || transcriptionFailure?.recording_saved;
    return (
      <div dir={direction} className={stageClass}>
        <OverlayToast
          key={`${state}-${shows}`}
          failure
          busy={retrying}
          actions={[
            { label: t("modelReadiness.retry"), onPress: () => void retry() },
          ]}
          onTimeout={
            leaves
              ? () =>
                  void (models
                    ? commands.dismissOverlayPresentation()
                    : commands.dismissFailedDictation())
              : undefined
          }
        >
          {t("overlay.failed")}
        </OverlayToast>
      </div>
    );
  }

  if (modal) {
    const circumference = 2 * Math.PI * RING_R;
    const chords = modalChords();
    const shots = modal.screenshots;
    return (
      <div
        dir={direction}
        className={`ov-stage${isPresentationExiting ? " presentation-exit" : ""}`}
      >
        <div
          className={`fallback-card fb-modal${shots.length ? " with-shots" : ""}`}
          ref={cardRef}
          aria-keyshortcuts={chords?.save}
        >
          <div className="fb-head">
            <BrandMark size={22} />
            <h1 className="fb-msg fb-title">
              {t("talkmateUi.fallback.notPasted")}
            </h1>
            <button
              ref={closeRef}
              className={`fb-close${isCloseHovered ? " hovered" : ""}`}
              aria-label={t("common.close")}
              title={t("common.close")}
              onClick={() => void closeCopyFallback()}
            >
              <svg className="fb-ring" viewBox="0 0 26 26" aria-hidden="true">
                <circle
                  ref={ringRef}
                  cx="13"
                  cy="13"
                  r={RING_R}
                  transform="rotate(-90 13 13)"
                  style={{
                    strokeDasharray: circumference,
                    strokeDashoffset: circumference,
                  }}
                />
              </svg>
              <FallbackXmarkIcon className="fb-x" />
            </button>
          </div>
          <FadingScroll className="fb-body" dir="auto">
            {shots.length ? <MarkedText text={modal.text} /> : modal.text}
          </FadingScroll>
          <div className="fb-actions">
            {shots.length > 0 && (
              <FallbackScreenshots
                shots={shots}
                pointer={modalPointer}
                onDragging={(dragging) =>
                  (fallbackDraggingRef.current = dragging)
                }
              />
            )}
            <button
              className="fb-copy"
              aria-keyshortcuts={chords?.copy}
              aria-label={t(COPY_LABEL_KEYS[copyState])}
              // Copy on pointerdown, not click: this panel never becomes the
              // key window, so WKWebView treats every press as a "first mouse"
              // click and delays the click event past the synchronous
              // accepts-first-mouse round-trip. Reacting on pointerdown skips
              // that latency and the press-to-release gap, so the Copied
              // crossfade starts the moment the user presses — the timing the
              // native panel achieves with its instant press feedback. onClick
              // stays for keyboard activation; the fired guard dedupes.
              onPointerDown={(e) => {
                if (e.button === 0) void copyFallbackText();
              }}
              onClick={() => void copyFallbackText()}
            >
              <span className="fb-copy-label" aria-hidden="true">
                {(["idle", "copied", "failed"] as const).map((candidate) => (
                  <span
                    key={candidate}
                    className={`fb-copy-state${candidate === "copied" ? " fb-copied" : ""}${candidate === copyState ? "" : " hidden"}`}
                  >
                    {t(COPY_LABEL_KEYS[candidate])}
                    {candidate === "copied" && <FallbackCheckmarkIcon />}
                  </span>
                ))}
              </span>
            </button>
          </div>
        </div>
      </div>
    );
  }

  if (state === "vocabulary_suggestion" && suggestion) {
    const added =
      suggestion.kind === "learned" || suggestion.kind === "misspelling";
    return (
      <div dir={direction} className={stageClass}>
        <OverlayToast
          key={`${shows}-${cards.length}`}
          busy={savingWord}
          actions={
            added
              ? [
                  {
                    label: t("talkmateUi.common.undo"),
                    onPress: () => void handleWord("undo"),
                  },
                ]
              : [
                  {
                    label: t("talkmateUi.common.notNow"),
                    onPress: () => void handleWord("dismissed"),
                  },
                  {
                    label: t(
                      suggestion.kind === "new_alias"
                        ? "talkmateUi.common.yes"
                        : "talkmateUi.common.add",
                    ),
                    onPress: () => void handleWord("accept"),
                  },
                ]
          }
          onTimeout={() => void handleWord("ignored")}
        >
          {wordError ? (
            t(
              added
                ? "talkmateUi.suggestion.undoFailed"
                : "talkmateUi.suggestion.failed",
            )
          ) : (
            <VocabularyText card={suggestion} />
          )}
        </OverlayToast>
      </div>
    );
  }

  if (
    state === "write" &&
    (writeCard?.kind === "result" || writeCard?.kind === "notice")
  ) {
    return (
      <div
        dir={direction}
        className={`ov-stage${isPresentationExiting ? " presentation-exit" : ""}`}
      >
        <WriteForMeCard card={writeCard} />
      </div>
    );
  }

  if (state === "took_over") {
    if (awayComputer === undefined) return null;
    return (
      <div
        dir={direction}
        className={`ov-stage${isPresentationExiting ? " presentation-exit" : ""}`}
      >
        <div className="notice-card" role="status">
          {awayComputer && (
            <h1>{t("overlay.computerAway", { name: awayComputer })}</h1>
          )}
          <p>{t("overlay.usingThisComputer")}</p>
        </div>
      </div>
    );
  }

  // Payload-bearing cards stay transparent until their content arrives.
  // Never fall through to a recording capsule inside an expanded modal window.
  if (
    state === "copy_fallback" ||
    state === "transcription_failure" ||
    state === "vocabulary_suggestion" ||
    (state === "write" && !writeCapsule)
  )
    return null;

  if (state === "models_preparing" || state === "models_ready") {
    return (
      <div
        dir={direction}
        className={`ov-stage${isPresentationExiting ? " presentation-exit" : ""}`}
      >
        <div className="fallback-card model-readiness-card">
          <div className="fb-head">
            <BrandMark size={22} />
            <span className="fb-msg" role="status">
              {t(
                state === "models_preparing"
                  ? "modelReadiness.preparing"
                  : "modelReadiness.ready",
              )}
            </span>
            <button
              type="button"
              className="fb-close"
              aria-label={t("common.close")}
              onClick={() => void commands.cancelOperation()}
            >
              <FallbackXmarkIcon className="fb-x" />
            </button>
          </div>
          <div className="model-readiness-body" aria-hidden="true">
            <StitchLoader finished={state === "models_ready"} />
          </div>
        </div>
      </div>
    );
  }

  // A Write for me request always has its controls: cancel, and ✓ to
  // finish while it listens. While the model writes, ✓ keeps its place but
  // hides, so the capsule never changes size.
  const showControls = latched || writeCapsule;
  const controls = showControls
    ? {
        cancel: { label: "cancel", onPress: () => commands.cancelOperation() },
        accept: writeWorks
          ? null
          : { label: "accept", onPress: () => commands.finishOperation() },
      }
    : undefined;

  // Write for me always shows its request's card. It says what to say
  // until speech is heard, then that it is listening, centred, until words
  // arrive, and the whole time without live transcription. The words heard
  // stay while the request is transcribed. While the model writes, it
  // shows the request.
  const speaking = writeCard?.kind === "listening" && writeCard.speaking;
  const heard = live && (speaking || writeTranscribes) ? transcript : null;
  // Dictated while editing: the words show where they will go in the
  // request typed so far, at its caret.
  const writeCardText =
    writeCard?.kind === "working" && writeCard.request
      ? { settled: writeCard.request, tentative: "" }
      : addsTo
        ? insertedPreview(addsTo, heard)
        : heard;
  // A click on it while listening: type the request instead. The
  // microphone stops and nothing heard is sent; the editor opens with the
  // words shown so far.
  const typeInstead = {
    label: t("write.typeInstead"),
    onPress: () =>
      void commands.writeTypeInstead(
        `${heard?.settled ?? ""}${heard?.tentative ?? ""}`.trim(),
      ),
  };

  return (
    <div
      dir={direction}
      className={`ov-stage ov-fade ${isVisible || parked ? "show" : ""}${writeCapsule && isPresentationExiting ? " presentation-exit" : ""}`}
      aria-hidden={parked || undefined}
    >
      <div className="cap-stack">
        <DictationCapsule
          indicator={indicator}
          orb={orb}
          waveform={waveform}
          controls={controls}
          working={writeWrites}
        />
        {writeCapsule ? (
          <LiveTranscriptCard
            transcript={writeCardText}
            listening={writeHears}
            placeholder={t(
              speaking || writeTranscribes
                ? "write.listening"
                : "write.placeholder.write",
            )}
            centred={writeWorks}
            press={writeHears ? typeInstead : undefined}
          />
        ) : (
          live && (
            <LiveTranscriptCard
              transcript={transcript}
              listening={state === "recording"}
            />
          )
        )}
      </div>
    </div>
  );
};

export default RecordingOverlay;
