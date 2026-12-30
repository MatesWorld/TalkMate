import { Tabs as TabsRoot, TabsList, TabsTab } from "@ui-sdk/react/tabs";
import React, { useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { QRCodeSVG } from "qrcode.react";
import { commands } from "@/bindings";
import type { Device, FoundComputer, PairingCode } from "@/bindings";
import {
  GET_TALKMATE_COMPUTER_URL,
  GET_TALKMATE_IPHONE_URL,
} from "@/lib/constants/appLinks";
import { useAiModelsStore } from "../../../stores/aiModelsStore";
import { BrandMark } from "../../icons/TalkMateLogo";
import { formatShortRelativeTime } from "../../notes/noteDates";
import {
  ArrowLeftIcon,
  ArrowRightIcon,
  CheckmarkIcon,
  ChevronRightIcon,
  DownloadIcon,
  PlusIcon,
} from "../../icons/sf";
import { Button } from "../../shadcn/button";
import { PrimaryButton, SecondaryButton } from "../../shared/dialogChrome";
import { DeviceRow, deviceTileClass, Row } from "../../shared/SettingsRows";
import { SettingsGroup } from "../../ui/SettingsGroup";
import { Dialog } from "../../ui/Dialog";
import { useRun } from "./parts";
import { AppleIcon, LaptopIcon, PhoneIcon, ScanIcon } from "./icons";

/** The screens of the Add a device window. */
type Step = "add" | "getApp" | "connect" | "enterCode";

/** "Active now", or how long ago the device last used the models. */
function useLastActive() {
  const { t, i18n } = useTranslation();
  return (device: Device) => {
    if (Date.now() / 1000 - device.active < 2 * 60)
      return t("settings.aiModels.devices.activeNow");
    return t("settings.aiModels.devices.activeAgo", {
      time: formatShortRelativeTime(
        new Date(device.active * 1000).toISOString(),
        i18n.language,
      ),
    });
  };
}

/**
 * Other devices that use this computer's models: Add device, then each with
 * when it was last active, and Remove. A device uses whatever this computer
 * is set up with, API models included; the keys stay on this computer.
 */
export const OtherDevices: React.FC = () => {
  const { t } = useTranslation();
  const run = useRun();
  const lastActive = useLastActive();
  const devices = useAiModelsStore((state) => state.status?.devices) ?? [];
  const ready = useAiModelsStore((state) => state.status !== null);
  const [step, setStep] = useState<Step | null>(null);

  return (
    <>
      <SettingsGroup
        title={t("settings.devices.models")}
        action={
          <Button disabled={!ready} onClick={() => setStep("add")}>
            <PlusIcon size={14} />
            {t("settings.aiModels.devices.add")}
          </Button>
        }
      >
        {ready && devices.length === 0 && (
          <Row title={t("settings.devices.synced.none")}>{null}</Row>
        )}
        {devices.map((device) => (
          <DeviceRow
            key={device.id}
            icon={device.kind === "phone" ? <PhoneIcon /> : <LaptopIcon />}
            name={device.name}
            about={lastActive(device)}
          >
            <Button
              aria-label={t("settings.devices.synced.removeDevice", {
                name: device.name,
              })}
              onClick={() => void run(commands.disconnectDevice(device.id))}
            >
              {t("settings.devices.synced.remove")}
            </Button>
          </DeviceRow>
        ))}
      </SettingsGroup>
      {step && (
        <AddDeviceDialog
          step={step}
          setStep={setStep}
          onClose={() => setStep(null)}
        />
      )}
    </>
  );
};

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

/** Two or more choices in a row, one of them picked: a raised tile with
    accent text on the sunk track. The arrow keys move between them. */
export function Tabs<T extends string>({
  tabs,
  picked,
  onPick,
}: {
  tabs: { id: T; label: string; icon: React.ReactNode }[];
  picked: T;
  onPick: (id: T) => void;
}) {
  return (
    <TabsRoot
      value={picked}
      onValueChange={(value) => {
        if (value) onPick(value);
      }}
      className="contents"
    >
      <TabsList className="inline-flex gap-0.5 rounded-md bg-surface-sunk p-[3px]">
        {tabs.map((tab) => (
          <TabsTab
            key={tab.id}
            value={tab.id}
            className="inline-flex cursor-pointer items-center gap-1.5 rounded-sm px-3 py-[5px] text-caption font-medium text-text-muted transition-colors hover:text-text-secondary data-selected:bg-surface-raised data-selected:text-nav-selection-text data-selected:shadow-soft"
          >
            {tab.icon}
            {tab.label}
          </TabsTab>
        ))}
      </TabsList>
    </TabsRoot>
  );
}

export const Steps: React.FC<{ steps: string[] }> = ({ steps }) => (
  <ul className="text-center text-caption leading-[1.6] text-text-secondary">
    {steps.map((step) => (
      <li key={step}>{step}</li>
    ))}
  </ul>
);

export const pillClass =
  "inline-flex h-[26px] items-center gap-1.5 rounded-xs bg-surface-sunk px-2.5 text-[13px] font-medium text-text-secondary";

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

/**
 * The Add a device window. It asks first whether TalkMate is on the other
 * device, shows where to get it if not, then shows a one-time Pairing Code.
 * A computer that got a code from another computer types it here.
 */
const AddDeviceDialog: React.FC<{
  step: Step;
  setStep: (step: Step) => void;
  onClose: () => void;
}> = ({ step, setStep, onClose }) => {
  const { t } = useTranslation();
  const titles: Record<Step, string> = {
    add: t("settings.aiModels.devices.add"),
    getApp: t("settings.aiModels.devices.getApp.title"),
    connect: t("settings.aiModels.devices.connect.title"),
    enterCode: t("settings.aiModels.devices.enterCode.title"),
  };
  const back = () => setStep("add");
  return (
    <Dialog
      open
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={titles[step]}
      closeLabel={t("common.close")}
      width={440}
      contentClassName={step === "add" ? "" : "-mx-6 -mb-6"}
    >
      {step === "add" && <AskStep setStep={setStep} />}
      {step === "getApp" && (
        <GetAppStep onBack={back} onContinue={() => setStep("connect")} />
      )}
      {step === "connect" && <ConnectStep onBack={back} onAdded={onClose} />}
      {step === "enterCode" && <EnterCodeStep onBack={back} onDone={onClose} />}
    </Dialog>
  );
};

const AskStep: React.FC<{ setStep: (step: Step) => void }> = ({ setStep }) => {
  const { t } = useTranslation();
  const option = (
    to: Step,
    icon: React.ReactNode,
    label: string,
    hint: string,
  ) => (
    <button
      type="button"
      onClick={() => setStep(to)}
      className="flex w-full cursor-pointer items-center gap-3.5 rounded-lg border border-border bg-surface-raised px-3.5 py-3 text-start transition-colors hover:bg-overlay-hover"
    >
      <span className={deviceTileClass}>{icon}</span>
      <span className="min-w-0">
        <span className="block text-body-sm font-medium text-text-primary">
          {label}
        </span>
        <span className="mt-0.5 block text-[13px] text-text-muted">{hint}</span>
      </span>
      <ChevronRightIcon className="ms-auto text-text-muted rtl:-scale-x-100" />
    </button>
  );
  return (
    <div>
      <p className="mb-3.5 text-center text-body-sm font-medium text-text-primary">
        {t("settings.aiModels.devices.addDevice.question")}
      </p>
      <div className="flex flex-col gap-2">
        {option(
          "connect",
          <ScanIcon />,
          t("settings.aiModels.devices.addDevice.yes"),
          t("settings.aiModels.devices.addDevice.yesHint"),
        )}
        {option(
          "getApp",
          <DownloadIcon size={17} />,
          t("settings.aiModels.devices.addDevice.no"),
          t("settings.aiModels.devices.addDevice.noHint"),
        )}
      </div>
      <p className="mt-4 text-center text-supporting text-text-muted">
        {t("settings.aiModels.devices.addDevice.gotCode")}{" "}
        <button
          type="button"
          onClick={() => setStep("enterCode")}
          className="cursor-pointer font-medium text-accent underline underline-offset-[3px]"
        >
          {t("settings.aiModels.devices.enterCode.title")}
        </button>
      </p>
    </div>
  );
};

const GetAppStep: React.FC<{ onBack: () => void; onContinue: () => void }> = ({
  onBack,
  onContinue,
}) => {
  const { t } = useTranslation();
  const [device, setDevice] = useState<"iphone" | "computer">("iphone");
  return (
    <>
      <div className="flex flex-col items-center gap-3 px-6 pt-0.5 pb-1.5">
        <Tabs
          picked={device}
          onPick={setDevice}
          tabs={[
            {
              id: "iphone",
              // A product name, the same in every language.
              label: "iPhone",
              icon: <AppleIcon />,
            },
            {
              id: "computer",
              label: t("settings.aiModels.devices.computer"),
              icon: <LaptopIcon size={14} />,
            },
          ]}
        />
        {device === "iphone" ? (
          <>
            <QrCode value={GET_TALKMATE_IPHONE_URL} size={150}>
              <AppleIcon size={16} />
            </QrCode>
            <span className={pillClass}>
              <DownloadIcon size={14} />
              {t("settings.aiModels.devices.getApp.opensAppStore")}
            </span>
            <Steps
              steps={[
                t("settings.aiModels.devices.getApp.pointCamera"),
                t("settings.aiModels.devices.getApp.install"),
              ]}
            />
          </>
        ) : (
          <>
            <div
              dir="ltr"
              className="pt-[22px] pb-1.5 text-heading-3 text-text-primary select-text"
            >
              {GET_TALKMATE_COMPUTER_URL.replace(/^https:\/\//, "")}
            </div>
            <Steps
              steps={[
                t("settings.aiModels.devices.getApp.openPage"),
                t("settings.aiModels.devices.getApp.install"),
              ]}
            />
          </>
        )}
      </div>
      <Foot onBack={onBack}>
        <PrimaryButton size="compact" onClick={onContinue}>
          {t("onboarding.setup.actions.next")}
          <ArrowRightIcon size={14} className="rtl:-scale-x-100" />
        </PrimaryButton>
      </Foot>
    </>
  );
};

/** One after another: making a code and cancelling one must reach the
    models in the order they were asked for. */
let pairingQueue: Promise<unknown> = Promise.resolve();
const queued = <T,>(action: () => Promise<T>): Promise<T> => {
  const next = pairingQueue.then(action, action);
  pairingQueue = next.catch(() => {});
  return next;
};

/** Minutes and seconds left, as "1:54". */
export const clock = (seconds: number) =>
  `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}`;

/**
 * Shows one live Pairing Code with its countdown: as a QR code for a phone,
 * and as six digits for a computer. The code is cancelled when this screen
 * goes, and the window closes when a device was added with it.
 */
const ConnectStep: React.FC<{ onBack: () => void; onAdded: () => void }> = ({
  onBack,
  onAdded,
}) => {
  const { t } = useTranslation();
  const run = useRun();
  const devices = useAiModelsStore((state) => state.status?.devices.length);
  // The digits have one try: a computer that got them wrong, or gave up,
  // used them up. The QR code still adds a phone until it runs out.
  const digitsUsed = useAiModelsStore(
    (state) => state.status?.pairing === true && !state.status.pairing_digits,
  );

  return (
    <PairingCodeStep
      onBack={onBack}
      onAdded={onAdded}
      devices={devices}
      digitsUsed={digitsUsed}
      createCode={async () => {
        const result = await queued(() => commands.createPairingCode());
        return (await run(Promise.resolve(result))) && result.status === "ok"
          ? result.data
          : null;
      }}
      cancelCode={() => queued(() => commands.cancelPairingCode())}
      phoneSteps={[
        t("settings.aiModels.devices.connect.phoneStep1"),
        t("settings.aiModels.devices.connect.phoneStep2"),
        t("settings.aiModels.devices.connect.phoneStep3"),
      ]}
      computerSteps={[
        t("settings.aiModels.devices.connect.computerStep1"),
        t("settings.aiModels.devices.connect.computerStep2"),
        t("settings.aiModels.devices.connect.computerStep3"),
      ]}
    />
  );
};

export function PairingCodeStep({
  onBack,
  onAdded,
  devices,
  digitsUsed,
  createCode,
  cancelCode,
  compact,
  phoneSteps,
  computerSteps,
  children,
}: {
  onBack: () => void;
  onAdded: () => void;
  devices: number | undefined;
  digitsUsed: boolean;
  createCode: () => Promise<PairingCode | null>;
  cancelCode: () => Promise<unknown>;
  compact?: boolean;
  phoneSteps: string[];
  computerSteps: string[];
  children?: React.ReactNode;
}) {
  const { t } = useTranslation();
  const [device, setDevice] = useState<"phone" | "computer">("phone");
  const [code, setCode] = useState<PairingCode | null>(null);
  const [secondsLeft, setSecondsLeft] = useState(0);
  const devicesAtStart = useRef(devices);

  const makeCode = async () => {
    const next = await createCode();
    if (!next) return;
    setCode(next);
    setSecondsLeft(next.expires_in);
  };
  useEffect(() => {
    void makeCode();
    return () => {
      void cancelCode();
    };
    // Once, when the screen opens.
  }, []);

  useEffect(() => {
    if (!code) return;
    const expires = Date.now() + code.expires_in * 1000;
    const timer = setInterval(
      () =>
        setSecondsLeft(Math.max(0, Math.ceil((expires - Date.now()) / 1000))),
      500,
    );
    return () => clearInterval(timer);
  }, [code]);

  useEffect(() => {
    if (
      devices !== undefined &&
      devicesAtStart.current !== undefined &&
      devices > devicesAtStart.current
    )
      onAdded();
  }, [devices, onAdded]);

  const expired =
    code !== null &&
    (secondsLeft === 0 || (device === "computer" && digitsUsed));
  const timer = (
    <span
      className={`${compact ? "text-caption" : "text-supporting"} text-text-muted tabular-nums`}
    >
      {clock(secondsLeft)}
    </span>
  );

  return (
    <>
      <div className="flex min-h-[322px] flex-col items-center gap-3 px-6 pt-0.5 pb-1.5">
        <Tabs
          picked={device}
          onPick={setDevice}
          tabs={[
            {
              id: "phone",
              label: t("settings.aiModels.devices.phone"),
              icon: <PhoneIcon size={14} />,
            },
            {
              id: "computer",
              label: t("settings.aiModels.devices.computer"),
              icon: <LaptopIcon size={14} />,
            },
          ]}
        />
        {expired ? (
          <div className="flex flex-1 flex-col items-center justify-center gap-3">
            <p className="text-body-sm font-medium text-text-primary">
              {t("settings.aiModels.devices.connect.expired")}
            </p>
            <SecondaryButton size="compact" onClick={() => void makeCode()}>
              {t("settings.aiModels.devices.connect.newCode")}
            </SecondaryButton>
          </div>
        ) : code === null ? null : device === "phone" ? (
          <>
            <QrCode value={code.link} size={170}>
              {/* eslint-disable-next-line no-restricted-syntax -- On the QR code's dark mark. */}
              <BrandMark size={22} fill="#ffffff" />
            </QrCode>
            <span className={pillClass}>
              <ScanIcon size={14} />
              {t("settings.aiModels.devices.connect.scan")} {timer}
            </span>
            <Steps steps={phoneSteps} />
          </>
        ) : (
          <>
            <div
              dir="ltr"
              aria-label={code.code.split("").join(" ")}
              className={`pt-[22px] pb-1.5 ${compact ? "text-heading-1" : "text-[40px] leading-tight"} font-semibold tabular-nums tracking-[0.08em] text-text-primary select-text`}
            >
              {`${code.code.slice(0, 3)} ${code.code.slice(3)}`}
            </div>
            <span className={pillClass}>
              {t("settings.aiModels.devices.connect.expiresIn")} {timer}
            </span>
            <div className="mt-2">
              <Steps steps={computerSteps} />
            </div>
            {children}
          </>
        )}
        {/* Windows asks once to let the models through its firewall. A "no"
            there leaves the other device unable to connect, with no sign why. */}
        {!expired &&
          code !== null &&
          document.documentElement.dataset.platform === "windows" && (
            <p
              className={`text-center ${compact ? "text-caption" : "text-[13px]"} text-text-muted`}
            >
              {t("settings.aiModels.devices.connect.firewall")}
            </p>
          )}
      </div>
      <Foot onBack={onBack}>
        {!expired && code !== null && (
          <button type="button" onClick={onBack} className={linkClass}>
            {t("settings.aiModels.devices.connect.cancelCode")}
          </button>
        )}
      </Foot>
    </>
  );
}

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
          className={`h-[50px] w-[42px] rounded-md border border-border-strong bg-surface-raised text-center text-[22px] font-medium tabular-nums text-text-primary outline-none focus:border-accent focus:shadow-[0_0_0_3px_var(--color-accent-soft)] ${
            index === CODE_LENGTH / 2 ? "ms-2" : ""
          }`}
        />
      ))}
    </div>
  );
};

/**
 * On the computer that wants to use another one's models: the computers
 * found on the same Wi-Fi, and the six digits that computer shows.
 */
const EnterCodeStep: React.FC<{ onBack: () => void; onDone: () => void }> = ({
  onBack,
  onDone,
}) => {
  const { t } = useTranslation();
  const run = useRun();
  // Null while looking.
  const [found, setFound] = useState<FoundComputer[] | null>(null);
  const [picked, setPicked] = useState<string | null>(null);
  const [digits, setDigits] = useState("");
  const [connecting, setConnecting] = useState(false);

  useEffect(() => {
    let current = true;
    void commands.findComputers().then((result) => {
      if (!current) return;
      const computers = result.status === "ok" ? result.data : [];
      setFound(computers);
      setPicked(computers[0]?.id ?? null);
    });
    return () => {
      current = false;
    };
  }, []);

  const connect = async () => {
    if (!picked || digits.length < CODE_LENGTH || connecting) return;
    setConnecting(true);
    const connected = await run(commands.connectToComputer(picked, digits));
    setConnecting(false);
    if (connected) onDone();
  };

  return (
    <>
      <div className="px-6">
        <h3 className="mt-1 text-eyebrow text-text-muted">
          {t("settings.aiModels.devices.enterCode.onYourWifi")}
        </h3>
        <div className="mt-1.5 flex flex-col gap-2">
          {found === null ? (
            <p className="py-2.5 text-caption text-text-muted">
              {t("settings.aiModels.devices.enterCode.looking")}
            </p>
          ) : found.length === 0 ? (
            <p className="py-2.5 text-caption text-text-muted">
              {t("settings.aiModels.devices.enterCode.noneFound")}
            </p>
          ) : (
            found.map((computer) => (
              <button
                key={computer.id}
                type="button"
                role="radio"
                aria-checked={computer.id === picked}
                onClick={() => setPicked(computer.id)}
                className={`flex cursor-pointer items-center gap-3 rounded-lg bg-surface-raised px-3.5 py-2.5 text-start ${
                  computer.id === picked
                    ? "border-[1.5px] border-accent"
                    : "border border-border"
                }`}
              >
                <span className={deviceTileClass}>
                  <LaptopIcon />
                </span>
                <span className="min-w-0">
                  <span className="block truncate text-body-sm font-medium text-text-primary">
                    {computer.name}
                  </span>
                  <span className="mt-0.5 block text-[13px] text-text-muted">
                    {computer.system}
                  </span>
                </span>
                {computer.id === picked && (
                  <CheckmarkIcon size={14} className="ms-auto" />
                )}
              </button>
            ))
          )}
        </div>
        <h3 className="mt-4 mb-2 text-eyebrow text-text-muted">
          {t("settings.aiModels.devices.enterCode.code")}
        </h3>
        <CodeBoxes
          digits={digits}
          onChange={setDigits}
          onEnter={() => void connect()}
        />
      </div>
      <Foot onBack={onBack}>
        <PrimaryButton
          size="compact"
          disabled={!picked || digits.length < CODE_LENGTH || connecting}
          onClick={() => void connect()}
        >
          {t("settings.aiModels.devices.enterCode.connect")}
        </PrimaryButton>
      </Foot>
    </>
  );
};
