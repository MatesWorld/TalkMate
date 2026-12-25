import React, { useCallback, useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { toast } from "@ui-sdk/react/toast";
import { commands } from "@/bindings";
import type {
  FoundComputer,
  Kind,
  NetworkSyncError,
  Result,
  SyncCode,
  SyncDevice,
} from "@/bindings";
import { useAiModelsStore } from "../../../stores/aiModelsStore";
import {
  followNetworkSync,
  useNetworkSyncStore,
} from "../../../stores/networkSyncStore";
import { BrandMark } from "../../icons/TalkMateLogo";
import { CheckmarkIcon, ChevronRightIcon, PlusIcon } from "../../icons/sf";
import { formatShortRelativeTime } from "../../notes/noteDates";
import { Button } from "../../shadcn/button";
import {
  DangerButton,
  PrimaryButton,
  SecondaryButton,
  fieldChrome,
} from "../../shared/dialogChrome";
import { DeviceRow, deviceTileClass, Row } from "../../shared/SettingsRows";
import { SettingsGroup } from "../../ui/SettingsGroup";
import { Dialog } from "../../ui/Dialog";
import { Switch } from "../../ui/ToggleSwitch";
import {
  CODE_LENGTH,
  CodeBoxes,
  Foot,
  OtherDevices,
  QrCode,
  Steps,
  Tabs,
  clock,
  linkClass,
  pillClass,
} from "../ai-models/OtherDevices";
import { LaptopIcon, PhoneIcon, ScanIcon } from "../ai-models/icons";

/** What paired devices can sync, in the order Settings lists it. Clipboard
    is off until the user turns it on. */
const KINDS: { kind: Kind; labelKey: string }[] = [
  { kind: "shortcut", labelKey: "tray.voiceShortcuts" },
  { kind: "vocabulary", labelKey: "tray.personalVocabulary" },
  { kind: "note", labelKey: "sidebar.notes" },
  { kind: "dictation", labelKey: "talkmateBar.recentDictations" },
  { kind: "clipboard", labelKey: "talkmateBar.clipboard" },
];

type Outcome = Result<unknown, NetworkSyncError> | NetworkSyncError | null;

/** Runs a change and says so when it fails. Resolves to whether it worked. */
function useRun() {
  const { t } = useTranslation();
  return useCallback(
    async (change: Promise<Outcome>) => {
      const outcome = await change;
      const error =
        outcome && "status" in outcome
          ? outcome.status === "error"
            ? outcome.error
            : null
          : outcome;
      if (!error) return true;
      toast.error(
        t(`settings.devices.problems.${error.problem}`, {
          defaultValue: t("settings.devices.problems.failed"),
        }),
      );
      return false;
    },
    [t],
  );
}

/**
 * Settings › Devices. Network access lets this computer sync with the user's
 * other devices directly, with no account and no cloud: over Wi‑Fi,
 * Ethernet or a VPN. Each device is paired once with a Pairing Code, and
 * each side chooses what it shares. Sharing the AI models (Other devices)
 * is separate: a device that uses the models sees nothing personal.
 */
export const DevicesSettings: React.FC = () => {
  const { t } = useTranslation();
  const run = useRun();
  const status = useNetworkSyncStore((state) => state.status);
  const models = useAiModelsStore((state) => state.status);
  const [adding, setAdding] = useState(false);
  useEffect(() => followNetworkSync(), []);

  const enabled = status?.enabled ?? false;
  const devices = status?.devices ?? [];
  // A computer that uses another one's models shares none of its own.
  const modelsElsewhere = models?.linked || models?.unreachable;

  return (
    <div className="flex flex-col gap-5">
      {!modelsElsewhere && <OtherDevices />}
      <SettingsGroup
        title={t("settings.devices.synced.title")}
        action={
          <Button disabled={!status?.listening} onClick={() => setAdding(true)}>
            <PlusIcon size={14} />
            {t("settings.aiModels.devices.add")}
          </Button>
        }
      >
        <Row
          title={t("settings.devices.networkAccess.title")}
          help={
            enabled &&
            status?.problem &&
            t("settings.devices.networkAccess.problem")
          }
        >
          <Switch
            checked={enabled}
            disabled={!status}
            aria-label={t("settings.devices.networkAccess.title")}
            onChange={(on) => void run(commands.setNetworkAccess(on))}
          />
        </Row>
        {devices.map((device) => (
          <PairedDeviceRow key={device.id} device={device} />
        ))}
      </SettingsGroup>

      {enabled && (
        <SettingsGroup title={t("settings.devices.kinds.title")}>
          {KINDS.map(({ kind, labelKey }) => (
            <Row key={kind} title={t(labelKey)}>
              <Switch
                checked={status?.kinds.includes(kind) ?? false}
                disabled={!status}
                aria-label={t(labelKey)}
                onChange={(on) =>
                  void run(commands.setNetworkSyncKind(kind, on))
                }
              />
            </Row>
          ))}
        </SettingsGroup>
      )}

      {adding && <AddSyncDeviceDialog onClose={() => setAdding(false)} />}
    </div>
  );
};

/** One paired device: what it is, how it stands, and Remove. */
const PairedDeviceRow: React.FC<{ device: SyncDevice }> = ({ device }) => {
  const { t, i18n } = useTranslation();
  const run = useRun();
  const [removing, setRemoving] = useState(false);
  const synced =
    device.last_synced !== null
      ? t("settings.devices.state.lastSynced", {
          time: formatShortRelativeTime(
            new Date(device.last_synced).toISOString(),
            i18n.language,
          ),
        })
      : null;
  const state =
    synced && (device.state === "up_to_date" || device.state === "waiting")
      ? synced
      : t(`settings.devices.state.${device.state}`);
  return (
    <DeviceRow
      icon={device.kind === "phone" ? <PhoneIcon /> : <LaptopIcon />}
      name={device.name}
      about={state}
    >
      <Button
        aria-label={t("settings.devices.synced.removeDevice", {
          name: device.name,
        })}
        onClick={() => setRemoving(true)}
      >
        {t("settings.devices.synced.remove")}
      </Button>
      <Dialog
        open={removing}
        onOpenChange={setRemoving}
        closeLabel={t("common.close")}
        title={t("settings.devices.synced.confirmRemove", {
          name: device.name,
        })}
        width={400}
        footer={
          <>
            <SecondaryButton onClick={() => setRemoving(false)}>
              {t("common.cancel")}
            </SecondaryButton>
            <DangerButton
              onClick={() => void run(commands.removeSyncDevice(device.id))}
            >
              {t("settings.devices.synced.remove")}
            </DangerButton>
          </>
        }
      >
        <p className="text-body-sm text-text-secondary">
          {t("settings.devices.synced.removeNote")}
        </p>
      </Dialog>
    </DeviceRow>
  );
};

type Step = "ask" | "show" | "enter";

/**
 * Pairs a device for sync. This computer shows a one-time Pairing Code, as
 * a QR code for a phone and six digits for a computer, or types the digits
 * another computer shows.
 */
const AddSyncDeviceDialog: React.FC<{ onClose: () => void }> = ({
  onClose,
}) => {
  const { t } = useTranslation();
  const [step, setStep] = useState<Step>("ask");
  const titles: Record<Step, string> = {
    ask: t("settings.aiModels.devices.add"),
    show: t("settings.devices.show.title"),
    enter: t("settings.devices.enter.title"),
  };
  const back = () => setStep("ask");
  return (
    <Dialog
      open
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={titles[step]}
      closeLabel={t("common.close")}
      width={440}
      contentClassName={step === "ask" ? "" : "-mx-6 -mb-6"}
    >
      {step === "ask" && <AskStep setStep={setStep} />}
      {step === "show" && <ShowCodeStep onBack={back} onAdded={onClose} />}
      {step === "enter" && <EnterCodeStep onBack={back} onDone={onClose} />}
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
        <span className="mt-0.5 block text-caption text-text-muted">
          {hint}
        </span>
      </span>
      <ChevronRightIcon className="ms-auto text-text-muted rtl:-scale-x-100" />
    </button>
  );
  return (
    <div className="flex flex-col gap-2">
      {option(
        "show",
        <ScanIcon />,
        t("settings.devices.add.show"),
        t("settings.devices.add.showHint"),
      )}
      {option(
        "enter",
        <LaptopIcon />,
        t("settings.devices.add.enter"),
        t("settings.devices.add.enterHint"),
      )}
      <p className="mt-2 text-center text-caption text-text-muted">
        {t("settings.devices.add.bothOn")}
      </p>
    </div>
  );
};

/** One after another: making a code and cancelling one must reach the app
    in the order they were asked for. */
let pairingQueue: Promise<unknown> = Promise.resolve();
const queued = <T,>(action: () => Promise<T>): Promise<T> => {
  const next = pairingQueue.then(action, action);
  pairingQueue = next.catch(() => {});
  return next;
};

/**
 * One live Pairing Code with its countdown. The code is cancelled when this
 * screen goes, and the window closes when a device paired with it.
 */
const ShowCodeStep: React.FC<{ onBack: () => void; onAdded: () => void }> = ({
  onBack,
  onAdded,
}) => {
  const { t } = useTranslation();
  const run = useRun();
  const [device, setDevice] = useState<"phone" | "computer">("phone");
  const [code, setCode] = useState<SyncCode | null>(null);
  const [secondsLeft, setSecondsLeft] = useState(0);
  const devices = useNetworkSyncStore((state) => state.status?.devices.length);
  // A computer that isn't found by itself is reached at a typed address.
  const addresses = useNetworkSyncStore((state) => state.status?.addresses);
  const devicesAtStart = useRef(devices);
  // The digits have one try. The QR code still pairs a phone until it runs
  // out.
  const digitsUsed = useNetworkSyncStore(
    (state) => state.status?.pairing === true && !state.status.pairing_digits,
  );

  const makeCode = async () => {
    const result = await queued(() => commands.createSyncCode());
    if (!(await run(Promise.resolve(result))) || result.status !== "ok") return;
    setCode(result.data);
    setSecondsLeft(result.data.expires_in);
  };
  useEffect(() => {
    void makeCode();
    return () => {
      void queued(() => commands.cancelSyncCode());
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
    <span className="text-caption text-text-muted tabular-nums">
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
            <Steps
              steps={[
                t("settings.devices.show.phoneStep1"),
                t("settings.devices.show.phoneStep2"),
                t("settings.aiModels.devices.connect.phoneStep3"),
              ]}
            />
          </>
        ) : (
          <>
            <div
              dir="ltr"
              aria-label={code.code.split("").join(" ")}
              className="pt-[22px] pb-1.5 text-heading-1 font-semibold tabular-nums tracking-[0.08em] text-text-primary select-text"
            >
              {`${code.code.slice(0, 3)} ${code.code.slice(3)}`}
            </div>
            <span className={pillClass}>
              {t("settings.aiModels.devices.connect.expiresIn")} {timer}
            </span>
            <div className="mt-2">
              <Steps
                steps={[
                  t("settings.aiModels.devices.connect.computerStep1"),
                  t("settings.devices.show.computerStep2"),
                  t("settings.devices.show.computerStep3"),
                ]}
              />
            </div>
            {addresses && addresses.length > 0 && (
              <p className="text-center text-caption text-text-muted select-text">
                {t("settings.devices.show.reachableAt", {
                  addresses: addresses.join(", "),
                })}
              </p>
            )}
          </>
        )}
        {!expired &&
          code !== null &&
          document.documentElement.dataset.platform === "windows" && (
            <p className="text-center text-caption text-text-muted">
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
};

/**
 * On the computer that pairs with another: the computers found on this
 * network, or the address of one that cannot be found (over a VPN, or on
 * another network), and the six digits it shows.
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
  const [address, setAddress] = useState("");
  const [digits, setDigits] = useState("");
  const [pairing, setPairing] = useState(false);

  useEffect(() => {
    let current = true;
    void commands.findSyncComputers().then((result) => {
      if (!current) return;
      const computers = result.status === "ok" ? result.data : [];
      setFound(computers);
      setPicked((now) => now ?? computers[0]?.id ?? null);
    });
    return () => {
      current = false;
    };
  }, []);

  const typed = address.trim() !== "";
  const ready = (typed || picked !== null) && digits.length === CODE_LENGTH;
  const pair = async () => {
    if (!ready || pairing) return;
    setPairing(true);
    const result = await commands.pairSyncComputer(
      typed ? null : picked,
      typed ? address.trim() : null,
      digits,
    );
    setPairing(false);
    if (!(await run(Promise.resolve(result))) || result.status !== "ok") {
      // The digits work once: the other computer needs a new code.
      setDigits("");
      return;
    }
    toast.success(t("settings.devices.enter.paired", { name: result.data }));
    onDone();
  };

  return (
    <>
      <div className="px-6">
        <h3 className="mt-1 text-eyebrow text-text-muted">
          {t("settings.devices.enter.found")}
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
            found.map((computer) => {
              const chosen = !typed && computer.id === picked;
              return (
                <button
                  key={computer.id}
                  type="button"
                  role="radio"
                  aria-checked={chosen}
                  onClick={() => {
                    setPicked(computer.id);
                    setAddress("");
                  }}
                  className={`flex cursor-pointer items-center gap-3 rounded-lg bg-surface-raised px-3.5 py-2.5 text-start ${
                    chosen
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
                    <span className="mt-0.5 block text-caption text-text-muted">
                      {computer.system}
                    </span>
                  </span>
                  {chosen && <CheckmarkIcon size={14} className="ms-auto" />}
                </button>
              );
            })
          )}
        </div>
        <label className="mt-3 block">
          <span className="mb-1.5 block text-caption font-medium text-text-secondary">
            {t("settings.devices.enter.address")}
          </span>
          <input
            value={address}
            onChange={(event) => setAddress(event.target.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter") void pair();
            }}
            dir="ltr"
            spellCheck={false}
            autoComplete="off"
            placeholder={t("settings.devices.enter.addressPlaceholder")}
            className={`h-9 w-full px-3 text-body-sm text-text-primary outline-none placeholder:text-text-muted ${fieldChrome}`}
          />
        </label>
        <h3 className="mt-4 mb-2 text-eyebrow text-text-muted">
          {t("settings.aiModels.devices.enterCode.code")}
        </h3>
        <CodeBoxes
          digits={digits}
          onChange={setDigits}
          onEnter={() => void pair()}
        />
      </div>
      <Foot onBack={onBack}>
        <PrimaryButton
          size="compact"
          disabled={!ready || pairing}
          onClick={() => void pair()}
        >
          {t("settings.devices.enter.pair")}
        </PrimaryButton>
      </Foot>
    </>
  );
};
