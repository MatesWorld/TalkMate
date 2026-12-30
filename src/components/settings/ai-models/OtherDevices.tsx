import React, { useRef } from "react";
import { useTranslation } from "react-i18next";
import { QRCodeSVG } from "qrcode.react";
import { ArrowLeftIcon } from "../../icons/sf";

/** A window's foot: Back on one side, the screen's action on the other. */
export const Foot: React.FC<{
  onBack: () => void;
  children?: React.ReactNode;
}> = ({ onBack, children }) => {
  const { t } = useTranslation();
  return (
    <div className="mt-4 flex min-h-[58px] items-center justify-between border-t border-border px-4 py-3">
      <button type="button" onClick={onBack} className={linkClass}>
        <ArrowLeftIcon size={14} className="rtl:-scale-x-100" />
        {t("onboarding.setup.actions.back")}
      </button>
      {children}
    </div>
  );
};

export const linkClass =
  "inline-flex cursor-pointer items-center gap-1.5 rounded-md px-2 py-1.5 text-caption font-medium text-text-secondary transition-colors hover:bg-overlay-hover hover:text-text-primary";

/* eslint-disable no-restricted-syntax -- A QR code is dark on white in both themes. */
/** A QR code on white, as a camera needs it, with a mark in the middle. */
export const QrCode: React.FC<{
  value: string;
  size: number;
  children: React.ReactNode;
}> = ({ value, size, children }) => (
  <div className="relative rounded-lg border border-border bg-white p-2">
    {/* The mark covers a part of the code, which this level allows for. */}
    <QRCodeSVG value={value} size={size} level="Q" fgColor="#111111" />
    <span className="absolute top-1/2 left-1/2 flex h-[34px] w-[34px] -translate-x-1/2 -translate-y-1/2 items-center justify-center rounded-md bg-[#191817] text-white shadow-[0_0_0_4px_#fff]">
      {children}
    </span>
  </div>
);
/* eslint-enable no-restricted-syntax */

/** One after another: making a code and cancelling one must reach the
    models in the order they were asked for. */
let pairingQueue: Promise<unknown> = Promise.resolve();
export const queuePairing = <T,>(action: () => Promise<T>): Promise<T> => {
  const next = pairingQueue.then(action, action);
  pairingQueue = next.catch(() => {});
  return next;
};

export const CODE_LENGTH = 6;

/** The six boxes a Pairing Code is typed in. Typing or pasting moves on to
    the next empty box; Backspace goes back; Enter submits. */
export const CodeBoxes: React.FC<{
  digits: string;
  onChange: (digits: string) => void;
  onEnter: () => void;
}> = ({ digits, onChange, onEnter }) => {
  const { t } = useTranslation();
  const boxes = useRef<(HTMLInputElement | null)[]>([]);
  /** Puts `typed` in from box `at` on, and moves to the next empty box. */
  const type = (at: number, typed: string) => {
    const next = (digits.slice(0, at) + typed.replace(/\D/g, "")).slice(
      0,
      CODE_LENGTH,
    );
    onChange(next);
    boxes.current[Math.min(next.length, CODE_LENGTH - 1)]?.focus();
  };
  return (
    <div dir="ltr" className="flex justify-center gap-2">
      {Array.from({ length: CODE_LENGTH }, (_, index) => (
        <input
          key={index}
          ref={(box) => {
            boxes.current[index] = box;
          }}
          value={digits[index] ?? ""}
          inputMode="numeric"
          autoComplete="off"
          aria-label={t("settings.aiModels.devices.enterCode.digit", {
            number: index + 1,
          })}
          onChange={(event) => type(index, event.target.value)}
          onPaste={(event) => {
            event.preventDefault();
            type(index, event.clipboardData.getData("text"));
          }}
          onKeyDown={(event) => {
            if (event.key === "Enter") onEnter();
            if (event.key !== "Backspace") return;
            event.preventDefault();
            const at = digits[index] ? index : index - 1;
            if (at < 0) return;
            onChange(digits.slice(0, at));
            boxes.current[at]?.focus();
          }}
          onFocus={(event) => event.target.select()}
          className={`h-[50px] w-[42px] rounded-md border border-border-strong bg-surface-raised text-center text-heading-2 font-medium tabular-nums text-text-primary outline-none focus:border-accent focus:shadow-[0_0_0_3px_var(--color-accent-soft)] ${
            index === CODE_LENGTH / 2 ? "ms-2" : ""
          }`}
        />
      ))}
    </div>
  );
};
