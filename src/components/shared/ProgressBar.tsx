/** A model download's progress bar with its percentage, shared by the setup
    assistant and the setup modal. `value` runs from 0 to 1. */
export function ProgressBar({ value }: { value: number }) {
  return (
    <div
      style={{
        marginTop: 20,
        width: "100%",
        display: "flex",
        alignItems: "center",
        gap: 12,
      }}
    >
      <div
        style={{
          flex: 1,
          height: 6,
          borderRadius: 999,
          background: "var(--color-surface-sunk)",
          overflow: "hidden",
        }}
      >
        <div
          style={{
            width: `${Math.round(value * 100)}%`,
            height: "100%",
            borderRadius: 999,
            background: "var(--color-accent)",
            transition: "width 220ms linear",
          }}
        />
      </div>
      <div
        style={{
          minWidth: 34,
          textAlign: "right",
          font: "500 12px/1 var(--font-sans)",
          fontVariantNumeric: "tabular-nums",
          color: "var(--color-text-muted)",
        }}
      >
        {`${Math.round(value * 100)}%`}
      </div>
    </div>
  );
}
