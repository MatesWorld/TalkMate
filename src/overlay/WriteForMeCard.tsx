import { listen } from "@tauri-apps/api/event";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import React, { useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { commands, type WriteCard, type WriteNotice } from "@/bindings";
import { BrandMark } from "@/components/icons/TalkMateLogo";
import {
  FallbackCheckmarkIcon,
  FallbackXmarkIcon,
  PencilIcon,
} from "@/components/icons/sf";
import { FadingScroll } from "./FadingScroll";

// How long a card waits before it goes by itself. While one shows, Escape,
// Tab and Enter belong to TalkMate, so none stays for ever.
const RESULT_DISMISS_MS = 120_000;
const NOTICE_DISMISS_MS = 8_000;
const NOTICE_WITH_ACTION_DISMISS_MS = 20_000;
/** The Copy Fallback Modal's: Copied shows, then the card closes. */
const COPIED_DISMISS_MS = 600;
/** A copy that fails is tried again this often before the card says so. */
const COPY_ATTEMPTS = 3;
const COPY_RETRY_MS = 120;

const NOTICE_KEYS: Record<WriteNotice, string> = {
  needs_model: "write.notice.needsModel",
  not_ready: "write.notice.notReady",
  failed: "write.notice.failed",
  unclear: "write.notice.unclear",
  not_heard: "write.notice.notHeard",
  secure_field: "write.notice.secureField",
  private_place: "write.notice.privatePlace",
  holds_secret: "write.notice.holdsSecret",
  too_long: "write.notice.tooLong",
  no_change: "write.notice.noChange",
  declined: "write.notice.declined",
  not_pasted: "write.notice.notPasted",
};

const COPY_LABEL_KEYS = {
  idle: "talkmateUi.common.copy",
  copied: "talkmateUi.fallback.copied",
  failed: "talkmateUi.fallback.copyFailed",
} as const;

type CopyState = keyof typeof COPY_LABEL_KEYS;

const dismiss = () => void commands.cancelOperation();

const wait = (ms: number) => new Promise((done) => setTimeout(done, ms));

/** Copies with Tauri's clipboard command, trying again a few times: the
    overlay is never the key window, so the browser's clipboard refuses, and
    another app may hold the system clipboard for a moment. */
async function copyText(text: string) {
  for (let attempt = 1; ; attempt++) {
    try {
      await writeText(text);
      return;
    } catch (error) {
      if (attempt >= COPY_ATTEMPTS) throw error;
      await wait(COPY_RETRY_MS);
    }
  }
}

/**
 * A button that acts on pointer down: the overlay never becomes the key
 * window, so a click arrives late (see the Copy Fallback Modal). The click
 * stays for the keyboard, and the one a pointer press ends with is passed
 * over, so one press acts once.
 */
const Press = React.forwardRef<
  HTMLButtonElement,
  {
    className: string;
    onPress: () => void;
    children: React.ReactNode;
    label?: string;
    keys?: string;
    focused: boolean;
    onFocus: () => void;
  }
>(({ className, onPress, children, label, keys, focused, onFocus }, ref) => {
  const pointerAt = useRef(-Infinity);
  return (
    <button
      ref={ref}
      type="button"
      className={`${className}${focused ? " wr-focused" : ""}`}
      aria-label={label}
      title={label}
      aria-keyshortcuts={keys}
      onFocus={onFocus}
      onPointerDown={(event) => {
        if (event.button !== 0) return;
        // Leave the insertion point in the app whose selection we checked.
        event.preventDefault();
        pointerAt.current = performance.now();
        onPress();
      }}
      onClick={() => {
        if (performance.now() - pointerAt.current > 1000) onPress();
      }}
    >
      {children}
    </button>
  );
});
Press.displayName = "Press";

/** The copy button's labels, stacked so the button keeps the widest one's
    width as Copy turns to Copied. */
const CopyLabel: React.FC<{ state: CopyState }> = ({ state }) => {
  const { t } = useTranslation();
  return (
    <span className="fb-copy-label" aria-hidden="true">
      {(["idle", "copied", "failed"] as const).map((candidate) => (
        <span
          key={candidate}
          className={`fb-copy-state${candidate === "copied" ? " fb-copied" : ""}${candidate === state ? "" : " hidden"}`}
        >
          {t(COPY_LABEL_KEYS[candidate])}
          {candidate === "copied" && <FallbackCheckmarkIcon />}
        </span>
      ))}
    </span>
  );
};

type Control = "close" | "edit" | "main";

/**
 * Write for me's result or notice, in the Copy Fallback Modal's card and
 * at its size: the request quoted at the top with a pencil to edit it,
 * what the model wrote or why nothing was done, and one button that
 * replaces the selection or copies. Escape closes it. Tab and Shift+Tab move through the close
 * button, the pencil and the main button; Enter presses the one in focus,
 * the main button until Tab moves it.
 */
export const WriteForMeCard: React.FC<{
  card: Extract<WriteCard, { kind: "result" | "notice" }>;
}> = ({ card }) => {
  const { t } = useTranslation();
  const [copied, setCopied] = useState<{ card: WriteCard; state: CopyState }>({
    card,
    state: "idle",
  });
  const copyState = copied.card === card ? copied.state : "idle";
  const copying = useRef(false);

  const request = card.request;
  const settings =
    card.kind === "notice" &&
    (card.reason === "needs_model" || card.reason === "not_ready");
  const copyable = card.text;
  // The request quoted at the top is not repeated beneath the message,
  // though Copy still copies it.
  const recover =
    copyable && copyable.trim() !== request?.trim() ? copyable : null;
  const main: "replace" | "copy" | "settings" | null =
    card.kind === "result"
      ? card.action
      : copyable
        ? "copy"
        : settings
          ? "settings"
          : null;

  // The controls in Tab order. The close button comes first, though it
  // shows at the end of the header.
  const order: Control[] = [
    "close",
    ...(request ? (["edit"] as const) : []),
    ...(main ? (["main"] as const) : []),
  ];
  const [focus, setFocus] = useState<{ card: WriteCard; control: Control }>({
    card,
    control: "main",
  });
  const focused =
    focus.card === card && order.includes(focus.control)
      ? focus.control
      : order[order.length - 1];
  // A ring only once the keyboard moved the focus, as :focus-visible does.
  const [keyboard, setKeyboard] = useState(false);
  const buttons = {
    close: useRef<HTMLButtonElement>(null),
    edit: useRef<HTMLButtonElement>(null),
    main: useRef<HTMLButtonElement>(null),
  };

  const copy = async () => {
    if (!copyable || copying.current || copyState === "copied") return;
    copying.current = true;
    try {
      await copyText(copyable);
      setCopied({ card, state: "copied" });
    } catch {
      setCopied({ card, state: "failed" });
    } finally {
      copying.current = false;
    }
  };

  const press = (control: Control) => {
    if (control === "close") return dismiss();
    if (control === "edit") return void commands.writeEditRequest();
    if (main === "replace") return void commands.writeAccept("replace");
    if (main === "copy") return void copy();
    if (main === "settings") return void commands.writeOpenSettings();
  };

  // Escape closes every card; Tab, Shift+Tab and Enter work its controls.
  // The backend arms them once the card is drawn.
  useEffect(() => {
    void commands.armWriteShortcuts();
  }, [card]);

  // The overlay never takes the keyboard, so those keys come from the
  // backend. Where the page has the keyboard (tests), they come as usual.
  const latest = useRef({ order, focused, press });
  latest.current = { order, focused, press };
  useEffect(() => {
    const move = (by: number) => {
      const { order, focused } = latest.current;
      const index = order.indexOf(focused);
      const control = order[(index + by + order.length) % order.length];
      setKeyboard(true);
      setFocus({ card, control });
      buttons[control].current?.focus({ preventScroll: true });
    };
    const unlisten = listen<"enter" | "next" | "previous">(
      "write-key",
      ({ payload }) => {
        if (payload === "next") move(1);
        else if (payload === "previous") move(-1);
        else latest.current.press(latest.current.focused);
      },
    );
    return () => void unlisten.then((stop) => stop());
  }, [card]);

  useEffect(() => {
    const waitMs =
      copyState === "copied"
        ? COPIED_DISMISS_MS
        : card.kind === "result"
          ? RESULT_DISMISS_MS
          : main
            ? NOTICE_WITH_ACTION_DISMISS_MS
            : NOTICE_DISMISS_MS;
    const timeout = setTimeout(dismiss, waitMs);
    return () => clearTimeout(timeout);
  }, [card, copyState, main]);

  const control = (name: Control) => ({
    ref: buttons[name],
    focused: keyboard && focused === name,
    onFocus: () => setFocus({ card, control: name }),
  });

  const head = (
    <div className="fb-head">
      <Press
        className="fb-close wr-close"
        label={t("common.close")}
        keys="Escape"
        onPress={dismiss}
        {...control("close")}
      >
        <FallbackXmarkIcon className="fb-x" />
      </Press>
      <BrandMark size={22} />
      <div className="wr-ask">
        {request && (
          <>
            <span className="wr-request" dir="auto">
              {t("write.quoted", { text: request })}
            </span>
            <Press
              className="wr-edit"
              label={t("write.editRequest")}
              onPress={() => void commands.writeEditRequest()}
              {...control("edit")}
            >
              <PencilIcon size={14} />
            </Press>
          </>
        )}
      </div>
    </div>
  );

  const body =
    card.kind === "result" ? (
      <FadingScroll className="fb-body" dir="auto" tabIndex={-1}>
        {card.text}
      </FadingScroll>
    ) : (
      <FadingScroll className="fb-body wr-notice-body" tabIndex={-1}>
        <p className="wr-message" role="alert">
          {t(NOTICE_KEYS[card.reason])}
        </p>
        {card.detail && (
          <p className="wr-detail" dir="auto">
            {card.detail}
          </p>
        )}
        {recover && (
          <p className="wr-recover" dir="auto">
            {recover}
          </p>
        )}
      </FadingScroll>
    );

  return (
    <div
      className={`fallback-card fb-modal wr-card wr-${card.kind}`}
      role="dialog"
      aria-label={t("write.name")}
    >
      {head}
      {body}
      {main && (
        <div className="fb-actions">
          <Press
            className="fb-copy wr-main"
            keys="Enter"
            label={
              main === "copy"
                ? t(COPY_LABEL_KEYS[copyState])
                : main === "replace"
                  ? t("write.replace")
                  : t("write.notice.openSettings")
            }
            onPress={() => press("main")}
            {...control("main")}
          >
            {main === "copy" ? (
              <CopyLabel state={copyState} />
            ) : main === "replace" ? (
              t("write.replace")
            ) : (
              t("write.notice.openSettings")
            )}
          </Press>
        </div>
      )}
    </div>
  );
};
