import React, { useId } from "react";
import { ModalFrame } from "./ModalFrame";
import { ModalTitle, ModalIconButton } from "../shared/dialogChrome";
import { XmarkIcon } from "../icons/sf";

interface DialogProps {
  open: boolean;
  title: React.ReactNode;
  children: React.ReactNode;
  onOpenChange: (open: boolean) => void;
  description?: React.ReactNode;
  footer?: React.ReactNode;
  /** Buttons in the title bar, before the close button. */
  actions?: React.ReactNode;
  closeLabel: string;
  dismissible?: boolean;
  closeOnBackdrop?: boolean;
  showCloseButton?: boolean;
  initialFocusRef?: React.RefObject<HTMLElement | null>;
  className?: string;
  contentClassName?: string;
  width?: number;
}

export const Dialog: React.FC<DialogProps> = ({
  open,
  title,
  children,
  onOpenChange,
  description,
  footer,
  actions,
  closeLabel,
  dismissible = true,
  closeOnBackdrop = true,
  showCloseButton = true,
  initialFocusRef,
  className = "",
  contentClassName = "",
  width,
}) => {
  const titleId = useId();
  const descriptionId = useId();
  if (!open) return null;
  return (
    <ModalFrame
      labelledBy={titleId}
      describedBy={description ? descriptionId : undefined}
      onDismiss={() => onOpenChange(false)}
      dismissible={dismissible}
      closeOnBackdrop={closeOnBackdrop}
      initialFocusRef={initialFocusRef}
      width={width}
      className={className}
    >
      <div className="flex shrink-0 items-start justify-between gap-4">
        <div className="min-w-0">
          <ModalTitle id={titleId}>{title}</ModalTitle>
          {description && (
            <p
              id={descriptionId}
              className="mt-2 text-[15px] text-text-secondary"
            >
              {description}
            </p>
          )}
        </div>
        <div className="flex shrink-0 items-center gap-1.5">
          {actions}
          {dismissible && showCloseButton && (
            <ModalIconButton
              onClick={() => onOpenChange(false)}
              aria-label={closeLabel}
            >
              <XmarkIcon />
            </ModalIconButton>
          )}
        </div>
      </div>
      <div className={`min-h-0 overflow-y-auto ${contentClassName}`}>
        {children}
      </div>
      {footer && (
        <div className="flex shrink-0 justify-end gap-3">{footer}</div>
      )}
    </ModalFrame>
  );
};
