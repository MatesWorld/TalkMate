import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from "react";
import { Trans, useTranslation } from "react-i18next";
import { toast } from "@ui-sdk/react/toast";
import { listen } from "@tauri-apps/api/event";
import { commands, type AppSettings } from "@/bindings";
import { usePaused } from "@/hooks/usePaused";
import {
  dictationShortcuts,
  doubleTapsToLatch,
  keyParts,
  keycapLabels,
  PUSH_TO_TALK_SLOTS,
  type Gesture,
  type Taught,
} from "@/lib/shortcuts";
import { useSettingsStore } from "@/stores/settingsStore";
import type { OSKey } from "./usePermission";
import { AudioWaveform, useAudioWaveform } from "../ui/AudioWaveform";
import {
  cleanupChanges,
  Filler,
  flightFrames,
  isSentence,
  landings,
  REVEAL,
  sampleWords,
  Spoken,
  Written,
  type Flight,
  type SaidWord,
} from "./CleanupReveal";
import { BackButton, Copy, MeadowIcon } from "./Meadow";
import { PracticeWindow, ROUNDS, type Round } from "./PracticeWindow";

/** How long what was really said shows before the cleanup works on it. */
const SAID_MS = 900;
/** `DOUBLE_TAP_INTERVAL` in shortcut/gesture.rs: until then, a press may be
    the first of two taps rather than a hold. */
const DOUBLE_TAP_MS = 350;

type Phase =
  | "idle"
  | "firstTap"
  | "interrupted"
  | "listening"
  | "processing"
  | "said"
  | "result";

/** Sent to the setup window by the native dictation pipeline. */
type PracticeEvent =
  | { state: "first_tap" }
  | { state: "listening"; binding_id: string }
  | { state: "latched" | "interrupted" | "processing" | "cancelled" | "empty" }
  | { state: "result"; said: string; text: string };

/** How a round asks for its shortcut: "either" is a hold or a double-tap. */
type Way = Gesture | "either";
interface Lesson extends Taught {
  way: Way;
}

const START: Record<Way, string> = {
  hold: "onboarding.setup.practice.hold",
  press: "onboarding.setup.practice.press",
  doubleTap: "onboarding.setup.practice.doubleTap",
  either: "onboarding.setup.practice.either",
};

/** The message teaches holding, the email hands-free and the list either
    way. Only teach double-tapping Push to talk for a single modifier or
    mouse button. Otherwise prefer a dedicated Hands-free shortcut. */
function lessonsFor(
  settings: AppSettings | null,
  os: OSKey,
): Record<Round, Lesson> {
  const { hold, handsFree } = dictationShortcuts(settings);
  const keys =
    os === "macos" ? "option" : os === "windows" ? "alt_left" : "alt";
  const first: Taught = hold ??
    handsFree ?? {
      id: PUSH_TO_TALK_SLOTS[0],
      binding: {
        id: PUSH_TO_TALK_SLOTS[0],
        name: "",
        description: "",
        default_binding: keys,
        current_binding: keys,
        double_tap: false,
      },
      gesture: "hold",
    };
  const as = (taught: Taught, way: Way = taught.gesture) => ({
    ...taught,
    way,
  });
  if (
    hold &&
    doubleTapsToLatch(hold.binding.current_binding) &&
    keyParts(hold.binding.current_binding).length === 1
  )
    return {
      question: as(hold),
      email: as(hold, "doubleTap"),
      list: as(hold, "either"),
    };
  return {
    question: as(first),
    email: as(handsFree ?? first),
    list: as(first),
  };
}

/** A sentence with the shortcut's keys in it. The whole sentence is
    translated, so the keys can sit anywhere in it. */
function Cue({
  text,
  keys,
  taps,
  held,
  live,
}: {
  text: (marker: string) => string;
  keys: string[];
  /** Two tap marks under the keys, and how many are made. */
  taps?: number;
  held: boolean;
  live: boolean;
}) {
  const marker = "\uFFFC";
  const [before, after] = text(marker).split(marker);
  return (
    <span className="setup-cue">
      <span>{before.trim()}</span>
      <span className="setup-keys" dir="ltr" data-held={held} data-live={live}>
        {keys.map((name, index) => (
          <kbd key={index}>{name}</kbd>
        ))}
        {taps !== undefined && (
          <span className="setup-taps" data-made={taps} aria-hidden="true">
            <i />
            <i />
          </span>
        )}
      </span>
      <span>{after?.trim()}</span>
    </span>
  );
}

interface Dictation {
  /** What was said, when it replaces the example on screen. */
  words?: SaidWord[];
  text: string;
  /** Which said word each written word was kept from. */
  from?: (number | undefined)[];
}

/** The space the landed phrases may use, in the frame's coordinates: below
    the controls, between the flowers and the grass in the corners. */
function clearing(canvas: HTMLElement) {
  const frame = canvas.getBoundingClientRect();
  const actions = canvas
    .querySelector(".setup-actions")
    ?.getBoundingClientRect();
  const middle = frame.left + frame.width / 2;
  const margin = 0.02 * frame.width;
  let left = 0.15 * frame.width;
  let right = 0.85 * frame.width;
  for (const flower of canvas.querySelectorAll(
    '.setup-scene[data-scene="practice"] :is(.setup-flora, .setup-verge)',
  )) {
    const box = flower.getBoundingClientRect();
    if (box.left + box.width / 2 < middle)
      left = Math.max(left, box.right - frame.left + margin);
    else right = Math.min(right, box.left - frame.left - margin);
  }
  return {
    width: frame.width,
    height: frame.height,
    floor: actions ? actions.bottom - frame.top : frame.height / 2,
    left,
    right,
  };
}

const prefersStill = () =>
  window.matchMedia("(prefers-reduced-motion: reduce)").matches;

/**
 * Real dictation practice, three rounds, each in an app's writing area: a
 * message, an email and a list. The user clicks into it, then uses their own
 * shortcut and talks. The screen shows their actual transcript, then the
 * cleaned text. Removed words leave on butterflies and the rest move into
 * place.
 */
export function PracticeStep({
  os,
  onDone,
  onBack,
}: {
  os: OSKey;
  /** Finished or skipped: setup is done. */
  onDone: () => void;
  onBack: () => void;
}) {
  const { t } = useTranslation();
  const settings = useSettingsStore((s) => s.settings);
  const { paused, resume } = usePaused();
  const [bindingId, setBindingId] = useState<string>();
  const [latched, setLatched] = useState(false);
  // A press that may still become a double-tap.
  const [fresh, setFresh] = useState(false);
  const [round, setRound] = useState(0);
  const [focused, setFocused] = useState(false);
  const [phase, setPhase] = useState<Phase>("idle");
  const [dictation, setDictation] = useState<Dictation | null>(null);
  const [flights, setFlights] = useState<Flight[]>([]);
  const spokenRef = useRef<HTMLDivElement>(null);
  const focusRef = useRef<HTMLButtonElement>(null);
  const windowRef = useRef<HTMLDivElement>(null);
  const timer = useRef<ReturnType<typeof setTimeout>>(undefined);
  const freshTimer = useRef<ReturnType<typeof setTimeout>>(undefined);
  // Where the window was before the instruction opened under it.
  const moved = useRef<number | null>(null);
  // Where the said words were, measured just before the cleaned text lands.
  const before = useRef<Map<number, { box: DOMRect; size: number }> | null>(
    null,
  );
  const flightId = useRef(0);

  const name = ROUNDS[round];
  const key = `onboarding.setup.practice.examples.${name}`;
  const speech = t(`${key}.speech`);
  const last = round === ROUNDS.length - 1;
  const lesson = lessonsFor(settings, os)[name];
  const doubleTapBinding =
    name === "email" && lesson.way === "doubleTap" ? lesson.id : null;

  // The shortcut is global. Native code uses this round only for recordings
  // that start with setup focused. Clear it on exit, not between rounds.
  useLayoutEffect(() => {
    void commands
      .setOnboardingPractice(name, doubleTapBinding)
      .catch(console.error);
  }, [name, doubleTapBinding]);
  useLayoutEffect(
    () => () => {
      void commands.setOnboardingPractice(null, null).catch(console.error);
    },
    [],
  );

  /** Shows the cleaned text: removed phrases leave on their butterflies,
      kept words close up. */
  const reveal = (next: Dictation) => {
    const stage = spokenRef.current;
    const canvas = stage?.closest<HTMLElement>(".setup-canvas");
    if (stage && canvas && !prefersStill() && next.from) {
      const size = (word: Element) =>
        parseFloat(getComputedStyle(word).fontSize);
      before.current = new Map(
        Array.from(
          stage.querySelectorAll<HTMLElement>("[data-said]"),
          (word) => [
            Number(word.dataset.said),
            { box: word.getBoundingClientRect(), size: size(word) },
          ],
        ),
      );
      const frame = canvas.getBoundingClientRect();
      const top = Math.min(
        ...Array.from(
          stage.querySelectorAll(".setup-kept, .setup-filler"),
          (word) => word.getBoundingClientRect().top,
        ),
      );
      // Only a phrase with a butterfly has a way to leave.
      const fillers = Array.from(
        stage.querySelectorAll<HTMLElement>(".setup-filler"),
      ).filter((filler) => filler.querySelector(".setup-flutter"));
      setFlights(
        fillers.map((filler, n) => {
          const box = filler.getBoundingClientRect();
          return {
            id: ++flightId.current,
            n,
            text: filler.textContent ?? "",
            x: box.left - frame.left,
            y: box.top - frame.top,
            width: box.width,
            height: box.height,
            fontSize: size(filler),
            up: box.top < top + box.height / 2,
          };
        }),
      );
    }
    setDictation(next);
    setPhase("result");
  };
  const revealRef = useRef(reveal);
  revealRef.current = reveal;

  useLayoutEffect(() => {
    const rects = before.current;
    before.current = null;
    if (phase !== "result" || !rects) return;
    const words =
      spokenRef.current?.querySelectorAll<HTMLElement>("[data-from]") ?? [];
    for (const word of words) {
      const from = rects.get(Number(word.dataset.from));
      if (!from) continue;
      const to = word.getBoundingClientRect();
      const dx = from.box.x + from.box.width / 2 - to.x - to.width / 2;
      const dy = from.box.y + from.box.height / 2 - to.y - to.height / 2;
      const scale = from.size / parseFloat(getComputedStyle(word).fontSize);
      word.animate(
        [
          { transform: `translate(${dx}px, ${dy}px) scale(${scale})` },
          { transform: "none" },
        ],
        {
          delay: REVEAL.keptDelay,
          duration: REVEAL.keptDuration,
          easing: "cubic-bezier(.2,.8,.3,1)",
          fill: "backwards",
        },
      );
    }
    // Words the cleanup added appear as the kept words settle.
    for (const word of spokenRef.current?.querySelectorAll(
      ".setup-kept:not([data-from])",
    ) ?? [])
      word.animate([{ opacity: 0 }, { opacity: 1 }], {
        delay: REVEAL.keptDelay + REVEAL.keptDuration / 2,
        duration: 300,
        fill: "backwards",
      });
  }, [phase, dictation]);

  // The phrases fly once the cleaned text and its controls are in place,
  // and stay in the clearing until the result is cleared.
  useLayoutEffect(() => {
    const canvas = spokenRef.current?.closest<HTMLElement>(".setup-canvas");
    if (!canvas || flights.length === 0) return;
    const nodes = Array.from(
      canvas.querySelectorAll<HTMLElement>(".setup-flight"),
    );
    const timers: ReturnType<typeof setTimeout>[] = [];
    const place = (launch: boolean) => {
      const area = clearing(canvas);
      const spots = landings(flights, area);
      flights.forEach((flight, i) => {
        const node = nodes[i];
        const butterfly = node?.querySelector<SVGElement>(".setup-flutter");
        if (!node || !butterfly) return;
        const frames = flightFrames(flight, spots[i], area);
        // Where it rests, which is also where its flight ends.
        node.style.transform = frames.word[frames.word.length - 1];
        butterfly.style.transform =
          frames.butterfly[frames.butterfly.length - 1];
        if (!launch) {
          // A resized frame moves the phrases straight to their new places.
          for (const part of [node, butterfly])
            part.getAnimations().forEach((animation) => animation.cancel());
          node.dataset.landed = "true";
          return;
        }
        const timing = {
          delay: REVEAL.stagger * i,
          duration: REVEAL.fly,
          fill: "backwards" as const,
        };
        node.animate({ transform: frames.word }, timing);
        butterfly
          .animate({ transform: frames.butterfly }, timing)
          .finished.then(() => {
            timers.push(
              setTimeout(() => (node.dataset.landed = "true"), REVEAL.settle),
            );
          })
          .catch(() => {});
      });
    };
    place(true);
    const resize = () => place(false);
    window.addEventListener("resize", resize);
    return () => {
      window.removeEventListener("resize", resize);
      timers.forEach(clearTimeout);
    };
  }, [flights]);

  /** Opens the writing area: the instruction appears under the window,
      which moves up to make room for it. */
  const focusField = useCallback(() => {
    setFocused((current) => {
      if (!current && !prefersStill())
        moved.current = windowRef.current?.getBoundingClientRect().top ?? null;
      return true;
    });
  }, []);
  useLayoutEffect(() => {
    const from = moved.current;
    moved.current = null;
    const node = windowRef.current;
    if (!focused || from === null || !node) return;
    const delta = from - node.getBoundingClientRect().top;
    if (Math.abs(delta) < 1) return;
    const motion = {
      duration: 320,
      easing: "cubic-bezier(.2,.74,.28,1)",
    };
    for (const part of node.parentElement?.querySelectorAll(
      ".setup-lesson-title, .setup-app",
    ) ?? [])
      part.animate(
        [{ transform: `translateY(${delta}px)` }, { transform: "none" }],
        motion,
      );
  }, [focused]);

  /** Back to the round's own sentence, ready to listen. */
  const clear = useCallback(() => {
    clearTimeout(timer.current);
    before.current = null;
    setDictation(null);
    setFlights([]);
  }, []);
  useEffect(
    () => () => {
      clearTimeout(timer.current);
      clearTimeout(freshTimer.current);
    },
    [],
  );

  const open = (next: number) => {
    clearTimeout(freshTimer.current);
    clear();
    setRound(next);
    setFocused(false);
    setPhase("idle");
  };

  // The native recorder owns shortcut timing, including quick taps and
  // double-taps. Only recordings started in setup reach these examples.
  useEffect(() => {
    let disposed = false;
    const unlisten = listen<PracticeEvent>(
      "practice-dictation",
      ({ payload }) => {
        if (disposed) return;
        clearTimeout(freshTimer.current);
        setFresh(false);
        // Escape can also cancel a normal dictation in another window.
        // Leave a completed practice result and its animation intact.
        if (payload.state === "cancelled") {
          setPhase((current) =>
            current === "firstTap" ||
            current === "listening" ||
            current === "processing"
              ? "idle"
              : current,
          );
          return;
        }
        if (payload.state === "latched") {
          setLatched(true);
          return;
        }
        // Only the native second press can start recording. The first
        // marker times out without ever showing the dictation capsule.
        if (payload.state === "first_tap") {
          if (!doubleTapBinding) return;
          clear();
          setFocused(true);
          setPhase("firstTap");
          freshTimer.current = setTimeout(
            () => setPhase("interrupted"),
            DOUBLE_TAP_MS,
          );
          return;
        }
        clear();
        switch (payload.state) {
          case "listening":
            setBindingId(payload.binding_id);
            setLatched(false);
            setFocused(true);
            setPhase("listening");
            setFresh(true);
            freshTimer.current = setTimeout(
              () => setFresh(false),
              DOUBLE_TAP_MS,
            );
            return;
          case "processing":
            setPhase("processing");
            return;
          case "interrupted":
            setFocused(true);
            setPhase("interrupted");
            return;
          case "empty":
            toast.error(t("settings.history.noSpeech"));
            setPhase("idle");
            return;
          case "result": {
            const { said, text } = payload;
            const changes = prefersStill()
              ? undefined
              : cleanupChanges(said, text);
            if (!changes) {
              revealRef.current({ text });
              return;
            }
            const next = { ...changes, text };
            setDictation(next);
            setPhase("said");
            timer.current = setTimeout(() => revealRef.current(next), SAID_MS);
          }
        }
      },
    );
    return () => {
      disposed = true;
      void unlisten.then((stop) => stop());
    };
  }, [clear, t, doubleTapBinding]);

  const listening = phase === "listening";
  const hearing = listening || phase === "processing";
  const busy = hearing || phase === "said";
  const waveform = useAudioWaveform(
    busy,
    listening ? "listening" : "processing",
    1.5,
  );
  const { update } = waveform;
  useEffect(() => {
    if (!listening) return;
    let cancelled = false;
    let unlisten: (() => void) | undefined;
    void listen<number[]>("mic-level", (event) => {
      if (!cancelled) update(event.payload || []);
    })
      .then((stop) => {
        if (cancelled) stop();
        else unlisten = stop;
      })
      .catch(console.warn);
    return () => {
      cancelled = true;
      unlisten?.();
      update([]);
    };
  }, [listening, update]);
  // Keyboard focus follows the screen: the writing area to open, then the
  // words in it.
  useEffect(() => {
    const focus = () =>
      (focused ? spokenRef.current : focusRef.current)?.focus({
        preventScroll: true,
      });
    focus();
    window.addEventListener("focus", focus);
    return () => window.removeEventListener("focus", focus);
  }, [round, phase, focused]);

  const done = phase === "result" && dictation !== null;
  // Paragraphs and lists take more room than one sentence.
  const solution = done && !isSentence(dictation.text);
  // The TalkMate Bar can also start a session while setup has focus.
  const fromBar = listening && bindingId === "transcribe";

  // The shortcut that is recording, else the one this round teaches.
  const recordingWith =
    listening && bindingId ? settings?.bindings?.[bindingId] : undefined;
  const binding = recordingWith ?? lesson.binding;
  const holds = recordingWith
    ? PUSH_TO_TALK_SLOTS.some((slot) => slot === bindingId)
    : lesson.gesture === "hold";
  const teachesTaps = lesson.way === "doubleTap" || lesson.way === "either";
  const twoTaps =
    recordingWith && bindingId !== lesson.id ? binding.double_tap : teachesTaps;
  let cue = START[lesson.way];
  if (recordingWith && !(fresh && holds && twoTaps))
    cue = holds
      ? latched
        ? "onboarding.setup.practice.tap"
        : "onboarding.setup.practice.release"
      : binding.double_tap
        ? "onboarding.setup.practice.doubleTapAgain"
        : "onboarding.setup.practice.pressAgain";
  const held = phase === "firstTap" || (!!recordingWith && holds && !latched);
  const live = !!recordingWith && !held;
  const taps = !twoTaps ? undefined : held ? 1 : live ? 2 : 0;
  const tip =
    phase === "interrupted" &&
    (doubleTapBinding || lesson.gesture === "hold") &&
    t(
      doubleTapBinding
        ? "onboarding.setup.practice.doubleTapOnly"
        : teachesTaps
          ? "onboarding.setup.practice.tapTwice"
          : "onboarding.setup.practice.keepHolding",
    );

  return (
    <>
      <Copy
        layout="lesson"
        data-state={phase}
        data-round={name}
        data-focused={focused}
        data-solution={solution}
        data-flying={flights.length > 0}
      >
        <h1 className="setup-heading setup-lesson-title">
          <Trans
            i18nKey={`onboarding.setup.practice.headlines.${
              name === "email" && lesson.way === "hold" ? "emailHold" : name
            }`}
            components={[<em key="accent" />]}
          />
        </h1>
        <div ref={windowRef} className="setup-window">
          <PracticeWindow round={name}>
            <div className="setup-field">
              <div
                ref={spokenRef}
                tabIndex={-1}
                className="setup-spoken"
                data-solution={solution}
                dir="auto"
              >
                {done ? (
                  <div role="status">
                    <Written text={dictation.text} from={dictation.from} />
                  </div>
                ) : (
                  <Spoken words={dictation?.words ?? sampleWords(speech)} />
                )}
              </div>
              {!focused && (
                <button
                  ref={focusRef}
                  type="button"
                  className="setup-focus"
                  onClick={focusField}
                >
                  {t(`${key}.focus`)}
                </button>
              )}
            </div>
          </PracticeWindow>
        </div>
        {(done || focused) && (
          <div className="setup-below">
            {done ? (
              <div className="setup-actions">
                <button
                  type="button"
                  className="setup-button"
                  onClick={() => (last ? onDone() : open(round + 1))}
                >
                  {t("onboarding.setup.actions.next")}
                  <MeadowIcon shape="next" />
                </button>
              </div>
            ) : (
              <div className="setup-instruction">
                <div className="setup-prompt" aria-live="polite">
                  {paused ? (
                    t("pause.title")
                  ) : (
                    <Cue
                      text={(marker) => t(cue, { key: marker })}
                      keys={keycapLabels(binding.current_binding, os, true)}
                      taps={taps}
                      held={held}
                      live={live}
                    />
                  )}
                </div>
                <div className="setup-under">
                  {busy ? (
                    <div className="setup-feedback" role="status">
                      <div
                        className="setup-capsule"
                        data-size="small"
                        aria-hidden="true"
                      >
                        <AudioWaveform waveform={waveform} />
                      </div>
                      <span className="sr-only">
                        {t(
                          listening
                            ? "onboarding.setup.practice.listening"
                            : "onboarding.setup.practice.cleaning",
                        )}
                      </span>
                      {fromBar && (
                        <button
                          type="button"
                          className="setup-quiet"
                          onClick={() => void commands.finishOperation()}
                        >
                          {t("onboarding.setup.practice.stopRecording")}
                        </button>
                      )}
                    </div>
                  ) : paused ? (
                    <button
                      type="button"
                      className="setup-button"
                      onClick={() => void resume()}
                    >
                      {t("pause.resume")}
                    </button>
                  ) : (
                    tip && (
                      <span className="setup-tip" role="status">
                        {tip}
                      </span>
                    )
                  )}
                </div>
              </div>
            )}
          </div>
        )}
      </Copy>
      {!busy && (
        <BackButton onClick={() => (round > 0 ? open(round - 1) : onBack())} />
      )}
      {!busy && !done && (
        <button
          type="button"
          className="setup-quiet setup-skip"
          onClick={onDone}
        >
          {t("onboarding.setup.practice.skip")}
        </button>
      )}
      {flights.map((flight) => (
        <div
          key={flight.id}
          className="setup-flight"
          aria-hidden="true"
          style={{
            width: flight.width,
            fontSize: flight.fontSize,
            lineHeight: `${flight.height}px`,
          }}
        >
          <Filler n={flight.n} text={flight.text} />
        </div>
      ))}
    </>
  );
}
