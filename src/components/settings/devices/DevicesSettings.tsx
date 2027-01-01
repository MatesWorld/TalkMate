import React, { useEffect, useRef, useState } from "react";
import { Trans, useTranslation } from "react-i18next";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@ui-sdk/react/tabs";
import { toast } from "@ui-sdk/react/toast";
import { commands } from "@/bindings";
import type { FoundComputer, Kind, SyncCode, SyncDevice } from "@/bindings";
import { useAiModelsStore } from "../../../stores/aiModelsStore";
import {
  followNetworkSync,
  useNetworkSyncStore,
} from "../../../stores/networkSyncStore";
import { copyWithToast, dismissFailedCopy } from "@/lib/copyToast";
import { BrandMark } from "../../icons/TalkMateLogo";
import {
  CheckmarkIcon,
  ChevronRightIcon,
  PlusIcon,
  DocOnDocIcon,
} from "../../icons/sf";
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
  queuePairing,
  QrCode,
  linkClass,
} from "../ai-models/OtherDevices";
import { useRun } from "../ai-models/parts";
import { LaptopIcon, PhoneIcon } from "../ai-models/icons";

/** What the dialog shows a code for. */
type Adding = "phone" | "computer";

/** What paired devices can sync, in the order Settings lists it. */
const KINDS: { kind: Kind; labelKey: string }[] = [
  { kind: "shortcut", labelKey: "tray.voiceShortcuts" },
  { kind: "vocabulary", labelKey: "tray.personalVocabulary" },
  { kind: "note", labelKey: "sidebar.notes" },
  { kind: "dictation", labelKey: "talkmateBar.recentDictations" },
  { kind: "clipboard", labelKey: "talkmateBar.clipboard" },
];

function deviceStatus(
  device: SyncDevice,
  language: string,
  t: ReturnType<typeof useTranslation>["t"],
) {
  if (
    device.last_synced &&
    (device.state === "up_to_date" || device.state === "waiting")
  ) {
    return t("settings.devices.state.lastSynced", {
      time: formatShortRelativeTime(
        new Date(device.last_synced).toISOString(),
        language,
      ),
    });
  }
  return t(`settings.devices.state.${device.state}`);
}

export const DevicesSettings: React.FC = () => {
  const { t, i18n } = useTranslation();
  const run = useRun("devices");
  const runModel = useRun();
  const status = useNetworkSyncStore((state) => state.status);
  const models = useAiModelsStore((state) => state.status);
  const [selected, select] = useState<string | null>(null);
  const [adding, setAdding] = useState<Adding | null>(null);
  const [removing, setRemoving] = useState(false);
  useEffect(() => followNetworkSync(), []);
  const devices = status?.devices ?? [];
  const canShare = !!models && !models.linked && !models.unreachable;
  const linked = new Set(devices.map((device) => device.model_device));
  const separate = canShare
    ? models.devices.filter((device) => !linked.has(device.id))
    : [];
  const hasDevices = devices.length > 0 || separate.length > 0;
  const current = devices.find((d) => d.id === selected);
  const hasModels =
    current?.model_device &&
    (!canShare ||
      models.devices.some((device) => device.id === current.model_device));
  const title = t("settings.devices.title");
  useEffect(() => {
    setAdding(null);
  }, [status?.listening, canShare]);
  useEffect(() => {
    if (!current) {
      select(null);
      setRemoving(false);
    }
  }, [current]);
  useEffect(() => {
    if (!current || removing || adding) return;
    const back = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        event.preventDefault();
        event.stopPropagation();
        select(null);
      }
    };
    window.addEventListener("keydown", back, true);
    return () => window.removeEventListener("keydown", back, true);
  }, [current, removing, adding]);
  const remove = async (device: SyncDevice) => {
    if (
      device.model_device &&
      canShare &&
      models.devices.some((d) => d.id === device.model_device)
    ) {
      if (!(await runModel(commands.disconnectDevice(device.model_device))))
        return;
    }
    if (await run(commands.removeSyncDevice(device.id))) {
      setRemoving(false);
      select(null);
    }
  };
  const add = status?.enabled && (
    <Button disabled={!status?.listening} onClick={() => setAdding("phone")}>
      <PlusIcon size={14} />
      {t("settings.aiModels.devices.add")}
    </Button>
  );
  return (
    <div className="flex flex-col gap-5">
      <h3 className="flex items-center gap-3 pt-7 text-heading-2 text-text-primary">
        {current ? (
          <>
            <button
              type="button"
              className="cursor-pointer text-text-muted hover:text-text-primary"
              onClick={() => select(null)}
            >
              {title}
            </button>
            <ChevronRightIcon className="shrink-0 text-text-muted" />
            <span className="truncate">{current.name}</span>
          </>
        ) : (
          title
        )}
      </h3>
      {current ? (
        <>
          {current.kind === "phone" && hasModels && (
            <SettingsGroup>
              <Row
                title={t("settings.devices.transcribe", {
                  device: current.system || current.name,
                })}
              >
                <Switch
                  checked={current.transcription}
                  disabled={current.state === "removed"}
                  aria-label={t("settings.devices.transcribe", {
                    device: current.system || current.name,
                  })}
                  onChange={(on) =>
                    void run(
                      commands.setNetworkSyncKind(
                        current.id,
                        "transcription",
                        on,
                      ),
                    )
                  }
                />
              </Row>
            </SettingsGroup>
          )}
          <SettingsGroup>
            {KINDS.map(({ kind, labelKey }) => (
              <Row key={kind} title={t(labelKey)}>
                <Switch
                  checked={current.kinds.includes(kind)}
                  disabled={current.state === "removed"}
                  aria-label={t(labelKey)}
                  onChange={(on) =>
                    void run(commands.setNetworkSyncKind(current.id, kind, on))
                  }
                />
              </Row>
            ))}
          </SettingsGroup>
          <div className="flex items-center justify-between gap-3">
            <span className="text-supporting text-text-muted">
              {deviceStatus(current, i18n.language, t)}
            </span>
            <div className="flex items-center gap-2">
              {current.kind === "phone" &&
                (!hasModels || current.state === "removed") &&
                canShare &&
                status?.listening && (
                  <Button onClick={() => setAdding("phone")}>
                    {t("settings.devices.finish")}
                  </Button>
                )}
              <Button onClick={() => setRemoving(true)}>
                {t("settings.devices.removeDevice")}
              </Button>
            </div>
          </div>
          <Dialog
            open={removing}
            onOpenChange={setRemoving}
            closeLabel={t("common.close")}
            title={t("settings.devices.synced.confirmRemove", {
              name: current.name,
            })}
            width={400}
            footer={
              <>
                <SecondaryButton onClick={() => setRemoving(false)}>
                  {t("common.cancel")}
                </SecondaryButton>
                <DangerButton onClick={() => void remove(current)}>
                  {t("settings.devices.synced.remove")}
                </DangerButton>
              </>
            }
          >
            <p className="text-body-sm text-text-secondary">
              {t("settings.devices.synced.removeNote")}
            </p>
          </Dialog>
        </>
      ) : (
        <>
          <SettingsGroup>
            <Row
              title={t("settings.devices.networkAccess.title")}
              help={
                status?.problem && t("settings.devices.networkAccess.problem")
              }
            >
              <Switch
                checked={!!status?.enabled}
                disabled={!status}
                aria-label={t("settings.devices.networkAccess.title")}
                onChange={(on) => void run(commands.setNetworkAccess(on))}
              />
            </Row>
          </SettingsGroup>
          {(status?.enabled || hasDevices) && (
            <SettingsGroup
              namedRegion
              title={t("settings.devices.paired")}
              action={add}
            >
              {!hasDevices && (
                <Row title={t("settings.devices.synced.none")}>{null}</Row>
              )}
              {devices.map((device) => (
                <button
                  key={device.id}
                  type="button"
                  className="block w-full cursor-pointer text-start hover:bg-overlay-hover"
                  onClick={() => select(device.id)}
                >
                  <DeviceRow
                    icon={
                      device.kind === "phone" ? (
                        <PhoneIcon size={16} />
                      ) : (
                        <LaptopIcon size={16} />
                      )
                    }
                    name={device.name}
                    about={deviceStatus(device, i18n.language, t)}
                  >
                    <ChevronRightIcon className="text-text-muted" />
                  </DeviceRow>
                </button>
              ))}
              {separate.map((device) => (
                <DeviceRow
                  key={device.id}
                  icon={
                    device.kind === "phone" ? <PhoneIcon /> : <LaptopIcon />
                  }
                  name={device.name}
                  about={t("settings.devices.notSyncing")}
                >
                  {status?.listening && (
                    <Button
                      onClick={() =>
                        setAdding(
                          device.kind === "phone" ? "phone" : "computer",
                        )
                      }
                    >
                      {t("settings.devices.finish")}
                    </Button>
                  )}
                  <Button
                    variant="link"
                    size="inline"
                    aria-label={t("settings.devices.synced.removeDevice", {
                      name: device.name,
                    })}
                    onClick={() =>
                      void runModel(commands.disconnectDevice(device.id))
                    }
                  >
                    {t("settings.devices.synced.remove")}
                  </Button>
                </DeviceRow>
              ))}
            </SettingsGroup>
          )}
        </>
      )}
      {adding && status?.listening && (
        <AddSyncDeviceDialog
          initial={adding}
          models={canShare}
          onClose={() => setAdding(null)}
        />
      )}
    </div>
  );
};

const tabClass =
  "h-8 min-w-0 flex-1 cursor-pointer truncate rounded-sm px-2 text-caption font-medium text-text-muted hover:text-text-primary aria-selected:bg-surface-selected aria-selected:text-text-primary aria-selected:shadow-soft";

function AddSyncDeviceDialog({
  initial,
  models,
  onClose,
}: {
  initial: Adding;
  models: boolean;
  onClose: () => void;
}) {
  const { t } = useTranslation();
  const [enter, setEnter] = useState(false);
  const [adding, setAdding] = useState(initial);
  // The code goes with the dialog, so there is nothing left to copy again.
  useEffect(() => () => void dismissFailedCopy(), []);
  return (
    <Dialog
      open
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={t(
        enter
          ? "settings.devices.enter.title"
          : "settings.aiModels.devices.add",
      )}
      closeLabel={t("common.close")}
      width={enter ? 440 : 400}
      contentClassName={enter ? "-mx-6 -mb-6" : ""}
    >
      {enter ? (
        <EnterCodeStep onBack={() => setEnter(false)} onDone={onClose} />
      ) : (
        <Tabs
          value={adding}
          onValueChange={(next) => {
            if (next) setAdding(next);
          }}
        >
          <TabsList
            aria-label={t("settings.devices.add.which")}
            className="mb-5 flex gap-0.5 rounded-md bg-surface-sunk p-0.5"
          >
            {(["phone", "computer"] as const).map((kind) => (
              <TabsTab key={kind} value={kind} className={tabClass}>
                {t(`settings.devices.add.${kind}`)}
              </TabsTab>
            ))}
          </TabsList>
          <ShowCodeStep
            models={models}
            onAdded={onClose}
            onEnterInstead={() => setEnter(true)}
          />
        </Tabs>
      )}
    </Dialog>
  );
}

/** The two tabs' contents. They show one Pairing Code: a phone scans it or
    takes the digits, and a computer takes the digits. */
function ShowCodeStep({
  models,
  onAdded,
  onEnterInstead,
}: {
  models: boolean;
  onAdded: () => void;
  onEnterInstead: () => void;
}) {
  const { t } = useTranslation();
  const run = useRun("devices");
  const [code, setCode] = useState<SyncCode | null>(null);
  const [failed, setFailed] = useState(false);
  const [generation, refresh] = useState(0);
  const pairing = useNetworkSyncStore((s) => s.status?.pairing);
  const digitsLive = useNetworkSyncStore((s) => s.status?.pairing_digits);
  const failedDigits = useNetworkSyncStore((s) => s.status?.pairing_failed);
  const seen = useRef(false);
  const deadline = useRef(0);
  useEffect(() => {
    let active = true;
    let timer: ReturnType<typeof setTimeout>;
    setCode(null);
    setFailed(false);
    seen.current = false;
    void queuePairing(async () => {
      if (!active) return;
      const started = Date.now();
      const model = models ? await commands.createPairingCode() : null;
      if (!active) return;
      const offer = model?.status === "ok" ? model.data : null;
      const result = await commands.createSyncCode(offer?.link ?? null);
      if (!active) return;
      if (!(await run(Promise.resolve(result))) || result.status !== "ok") {
        setFailed(true);
        return;
      }
      const next = result.data;
      deadline.current =
        started +
        1000 * Math.min(next.expires_in, offer?.expires_in ?? Infinity);
      seen.current = false;
      setCode(next);
      timer = setTimeout(
        () => refresh((n) => n + 1),
        Math.max(1000, deadline.current - Date.now()),
      );
    }).catch(() => {
      if (active) setFailed(true);
    });
    return () => {
      active = false;
      clearTimeout(timer);
      void queuePairing(async () => {
        await commands.cancelSyncCode();
        if (models) await commands.cancelPairingCode();
      });
    };
  }, [generation, models, run]);
  useEffect(() => {
    if (code && pairing) seen.current = true;
    if (code && seen.current && !pairing && Date.now() < deadline.current) {
      if (failedDigits) refresh((n) => n + 1);
      else onAdded();
    }
  }, [pairing, code, failedDigits, onAdded]);
  // Starting a digit exchange spends the digits. Let it finish without
  // replacing its ticket, but never offer a spent code to scan or copy.
  const spent = failed || (!!code && !!pairing && !digitsLive);
  const shown = spent ? null : code;
  const digits = (size: "small" | "large") =>
    shown && <PairingDigits code={shown.code} size={size} />;
  const waiting = spent ? (
    <Button className="mx-auto flex" onClick={() => refresh((n) => n + 1)}>
      {t("settings.aiModels.devices.connect.newCode")}
    </Button>
  ) : (
    <div className="text-center text-caption text-text-muted">
      {t("modelReadiness.preparing")}
    </div>
  );
  return (
    <>
      <TabsPanel value="phone">
        {shown ? (
          <>
            <div className="flex justify-center">
              <QrCode value={shown.link} size={176}>
                <BrandMark size={22} fill="white" />
              </QrCode>
            </div>
            <Where text="settings.devices.add.scan" className="my-4" />
            <div className="mb-2.5 flex items-center gap-3 text-supporting text-text-muted">
              <span className="h-px flex-1 bg-border" />
              {t("settings.devices.add.orEnter")}
              <span className="h-px flex-1 bg-border" />
            </div>
            {digits("small")}
          </>
        ) : (
          waiting
        )}
      </TabsPanel>
      <TabsPanel value="computer">
        {shown ? (
          <>
            <Where text="settings.devices.add.type" className="mt-1 mb-5" />
            {digits("large")}
          </>
        ) : (
          waiting
        )}
        <div className="mt-5 flex justify-center">
          <button type="button" className={linkClass} onClick={onEnterInstead}>
            {t("settings.devices.add.enterInstead")}
          </button>
        </div>
      </TabsPanel>
    </>
  );
}

/** Where to go on the other device. The places it names stand out. */
const Where: React.FC<{
  text: "settings.devices.add.scan" | "settings.devices.add.type";
  className: string;
}> = ({ text, className }) => (
  <p
    className={`text-center text-caption whitespace-pre-line text-text-secondary ${className}`}
  >
    <Trans
      i18nKey={text}
      components={{ b: <b className="font-medium text-text-primary" /> }}
    />
  </p>
);

/** The six digits, centred, with Copy beside them. */
const PairingDigits: React.FC<{ code: string; size: "small" | "large" }> = ({
  code,
  size,
}) => {
  const { t } = useTranslation();
  return (
    <div
      dir="ltr"
      className={`flex items-center justify-center ${size === "large" ? "gap-3" : "gap-1.5"}`}
    >
      {/* As wide as the button, so the digits stay in the middle. */}
      <span className="w-8" />
      <span
        className={`select-text text-text-primary tabular-nums ${size === "large" ? "text-code-large" : "text-code"}`}
      >
        {code.slice(0, 3)} {code.slice(3)}
      </span>
      <Button
        variant="ghost"
        size="icon"
        title={t("settings.devices.copy")}
        aria-label={t("settings.devices.copy")}
        onClick={() =>
          void copyWithToast(async () => {
            const result = await commands.copySyncCode();
            if (result.status === "error") throw result.error;
          })
        }
      >
        <DocOnDocIcon size={16} />
      </Button>
    </div>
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
  const run = useRun("devices");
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
