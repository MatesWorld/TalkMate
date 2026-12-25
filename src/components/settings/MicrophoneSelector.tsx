import React, { useEffect } from "react";
import { useTranslation } from "react-i18next";
import { Dropdown } from "../ui/Dropdown";
import { SettingContainer } from "../ui/SettingContainer";
import { useSettings } from "../../hooks/useSettings";

interface MicrophoneSelectorProps {
  grouped?: boolean;
}

export const MicrophoneSelector: React.FC<MicrophoneSelectorProps> = React.memo(
  ({ grouped = false }) => {
    const { t } = useTranslation();
    const {
      getSetting,
      updateSetting,
      isUpdating,
      isLoading,
      audioDevices,
      refreshAudioDevices,
    } = useSettings();

    // The backend's system-default sentinel ("Default") renders as the
    // "System Default" option, so no separate reset control is needed.
    const stored = getSetting("selected_microphone");
    const selectedMicrophone =
      !stored || stored === "default" || stored === "Default"
        ? "default"
        : stored;

    const microphoneOptions = [
      {
        value: "default",
        label: t("settings.sound.microphone.systemDefault"),
      },
      ...audioDevices
        .filter((device) => !device.is_default)
        .map((device) => ({ value: device.name, label: device.name })),
    ];

    // Display the effective choice without overwriting the saved preference.
    const effectiveMicrophone = microphoneOptions.some(
      (option) => option.value === selectedMicrophone,
    )
      ? selectedMicrophone
      : "default";

    useEffect(() => {
      let disposed = false;
      let timer: ReturnType<typeof setTimeout>;
      const refresh = async () => {
        if (!document.hidden) await refreshAudioDevices();
        if (!disposed) timer = setTimeout(refresh, 2000);
      };
      void refresh();
      return () => {
        disposed = true;
        clearTimeout(timer);
      };
    }, [refreshAudioDevices]);

    return (
      <SettingContainer
        title={t("settings.sound.microphone.title")}
        description=""
        grouped={grouped}
      >
        <Dropdown
          label={t("settings.sound.microphone.title")}
          options={microphoneOptions}
          selectedValue={effectiveMicrophone}
          onSelect={(deviceName) =>
            updateSetting("selected_microphone", deviceName)
          }
          placeholder={
            isLoading
              ? t("settings.sound.microphone.loading")
              : t("settings.sound.microphone.placeholder")
          }
          disabled={isUpdating("selected_microphone") || isLoading}
          onRefresh={refreshAudioDevices}
        />
      </SettingContainer>
    );
  },
);
