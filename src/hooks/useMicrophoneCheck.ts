import { useCallback, useEffect, useRef, useState } from "react";
import { listen } from "@tauri-apps/api/event";
import { commands, type MicrophoneCheckInput, type Result } from "@/bindings";
import { logInternalError } from "@/lib/internalLog";
import { useSettingsStore } from "@/stores/settingsStore";

function unwrap<T>(result: Result<T, string>): T {
  if (result.status === "error") throw new Error(result.error);
  return result.data;
}

interface MicrophoneLevels {
  session: string;
  levels: number[];
}

// Serialize stream changes, including Strict Mode remounts and device switches.
let pending: Promise<unknown> = Promise.resolve();
function enqueue(work: () => Promise<unknown>) {
  const next = pending.then(work, work);
  pending = next.catch(() => {});
  return next;
}

export function useMicrophoneCheck(active: boolean) {
  const settings = useSettingsStore((state) => state.settings);
  const devices = useSettingsStore((state) => state.audioDevices);
  const refreshDevices = useSettingsStore((state) => state.refreshAudioDevices);
  const refreshSettings = useSettingsStore((state) => state.refreshSettings);
  const [attempt, setAttempt] = useState(0);
  const [input, setInput] = useState<MicrophoneCheckInput | null>(null);
  const [updating, setUpdating] = useState(false);
  const available = devices.filter((device) => !device.is_default);
  const stored = input ? settings?.[input.setting] : null;
  const selected = available.some((device) => device.name === stored)
    ? stored!
    : "default";
  // Include actual default identity and device presence, so hot-plugging cannot
  // change the selector while leaving the meter attached to the old input.
  const device = JSON.stringify([
    input?.setting,
    selected,
    selected === "default" ? input?.default_device : null,
    settings?.selected_channel,
  ]);
  const ready = active && input !== null && settings !== null && !updating;

  useEffect(() => {
    if (!active) return;
    let disposed = false;
    let timer: ReturnType<typeof setTimeout>;
    const poll = async () => {
      try {
        const [next] = await Promise.all([
          commands.getMicrophoneCheckInput().then(unwrap),
          refreshDevices(),
        ]);
        if (!disposed) setInput(next);
      } catch (error) {
        if (!disposed) setStatus("error");
        console.warn("Could not read microphone input", error);
      }
      if (!disposed) timer = setTimeout(poll, 2000);
    };
    void poll();
    return () => {
      disposed = true;
      clearTimeout(timer);
    };
  }, [active, refreshDevices, attempt]);
  const [levels, setLevels] = useState<number[]>([]);
  const [status, setStatus] = useState<"starting" | "listening" | "error">(
    "starting",
  );
  const [hasHeardSound, setHasHeardSound] = useState(false);
  const stopRef = useRef<() => Promise<unknown>>(async () => {});

  useEffect(() => {
    setLevels([]);
    setHasHeardSound(false);
    setStatus("starting");
    if (!ready) return;

    const session = crypto.randomUUID();
    let disposed = false;
    let unlisten: (() => void) | undefined;
    let lastSample = Date.now();
    let timer: ReturnType<typeof setInterval> | undefined;
    let stopping: Promise<unknown> | undefined;
    const stop = () => {
      disposed = true;
      unlisten?.();
      unlisten = undefined;
      clearInterval(timer);
      stopping ??= enqueue(() =>
        commands.stopMicrophoneCheck(session).then(unwrap),
      );
      return stopping;
    };
    stopRef.current = stop;

    void enqueue(async () => {
      if (disposed) return;
      unlisten = await listen<MicrophoneLevels>(
        "microphone-check-levels",
        ({ payload }) => {
          if (disposed || payload.session !== session) return;
          lastSample = Date.now();
          const values = payload.levels.map((value) =>
            Number.isFinite(value) ? Math.max(0, Math.min(1, value)) : 0,
          );
          setLevels(values);
          setStatus("listening");
          // Keep confirmation for this microphone check, including later silence.
          if (values.some((value) => value > 0.15)) setHasHeardSound(true);
        },
      );
      if (disposed) {
        unlisten();
        unlisten = undefined;
        return;
      }
      unwrap(await commands.startMicrophoneCheck(session));
      if (disposed) return;
      lastSample = Date.now();
      timer = setInterval(() => {
        if (Date.now() - lastSample > 3000) {
          setStatus("error");
          setLevels([]);
          setHasHeardSound(false);
          void stop().catch(console.warn);
        }
      }, 500);
    }).catch((error) => {
      if (!disposed) {
        console.warn("Microphone check failed", error);
        setStatus("error");
        setLevels([]);
        setHasHeardSound(false);
        void stop().catch(console.warn);
      }
    });

    return () => {
      void stop().catch(console.warn);
    };
  }, [ready, device, attempt]);

  const stop = useCallback(() => stopRef.current(), []);
  const retry = useCallback(() => setAttempt((value) => value + 1), []);
  const select = async (value: string) => {
    if (!input || updating) return;
    setUpdating(true);
    try {
      await stop();
      const result =
        input.setting === "clamshell_microphone"
          ? await commands.setClamshellMicrophone(value)
          : await commands.setSelectedMicrophone(value);
      if (result.status === "error") throw new Error(result.error);
      await refreshSettings();
      setInput(await commands.getMicrophoneCheckInput().then(unwrap));
    } catch (error) {
      logInternalError("Could not change microphone", error);
      await refreshSettings();
      retry();
    } finally {
      setUpdating(false);
    }
  };
  return {
    levels,
    status,
    hasHeardSound,
    retry,
    stop,
    devices: available,
    selected,
    usesClamshell: input?.setting === "clamshell_microphone",
    select,
    updating: updating || input === null,
  };
}
