import React, { useId } from "react";
import { Switch as SwitchRoot, SwitchThumb } from "@ui-sdk/react/switch";
import { SettingContainer } from "./SettingContainer";

interface ToggleSwitchProps {
  checked: boolean;
  onChange: (checked: boolean) => void;
  disabled?: boolean;
  isUpdating?: boolean;
  label: string;
  description: string;
  /** A second muted line under the label. The switch is described by the
      lines under its label. */
  caption?: string;
  grouped?: boolean;
}

// The 38×22 switch is dark in light mode and cream in dark mode when on.
// The thumb stretches toward the other side while pressed.
export const Switch: React.FC<
  {
    id?: string;
    checked: boolean;
    onChange: (checked: boolean) => void;
    disabled?: boolean;
  } & Pick<
    React.AriaAttributes,
    "aria-label" | "aria-labelledby" | "aria-describedby"
  >
> = ({ id, checked, onChange, disabled = false, ...aria }) => (
  <SwitchRoot
    id={id}
    checked={checked}
    disabled={disabled}
    onCheckedChange={(next) => onChange(next)}
    className="group relative h-[22px] w-[38px] shrink-0 cursor-pointer rounded-full bg-switch-off transition-colors duration-200 data-checked:bg-switch-on data-disabled:cursor-not-allowed data-disabled:opacity-50"
    {...aria}
  >
    <SwitchThumb className="absolute top-0.5 start-0.5 h-[18px] w-[18px] rounded-full bg-switch-thumb-off shadow-soft transition-[translate,width] duration-200 group-enabled:group-active:w-[22px] data-checked:translate-x-4 data-checked:bg-switch-thumb-on data-checked:group-enabled:group-active:translate-x-3 rtl:data-checked:-translate-x-4 rtl:data-checked:group-enabled:group-active:-translate-x-3" />
  </SwitchRoot>
);

/** A settings row: label and description beside a `Switch`. */
export const ToggleSwitch: React.FC<ToggleSwitchProps> = ({
  checked,
  onChange,
  disabled = false,
  isUpdating = false,
  label,
  description,
  caption,
  grouped = false,
}) => {
  const captionId = useId();
  return (
    <SettingContainer
      title={label}
      description={description}
      caption={caption}
      captionId={captionId}
      grouped={grouped}
      disabled={disabled}
    >
      <Switch
        checked={checked}
        onChange={onChange}
        disabled={disabled || isUpdating}
        aria-label={label}
        aria-describedby={description || caption ? captionId : undefined}
      />
      {isUpdating && (
        <div className="absolute inset-0 flex items-center justify-center">
          <div className="h-4 w-4 animate-spin rounded-full border-2 border-text-primary border-t-transparent" />
        </div>
      )}
    </SettingContainer>
  );
};
