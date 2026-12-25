import type { AppSettings, ShortcutBinding } from "@/bindings";
import { formatKeyCombination, type OSType } from "@/lib/utils/keyboard";

/** Mirrors the backend's slots: every action takes up to three shortcuts,
    its own id, then `<id>_2` and `<id>_3`. */
export const slotsOf = (action: string) =>
  [action, `${action}_2`, `${action}_3`] as const;

/** The action a slot belongs to: `cancel_2` is Cancel. */
export const actionOf = (id: string) => id.replace(/_[23]$/, "");

/** Up to three shortcuts per dictation action. */
export const PUSH_TO_TALK_SLOTS = [
  "push_to_talk",
  "push_to_talk_2",
  "push_to_talk_3",
] as const;
export const HANDS_FREE_SLOTS = [
  "hands_free",
  "hands_free_2",
  "hands_free_3",
] as const;

const MODIFIER_TOKENS = new Set([
  "ctrl",
  "control",
  "shift",
  "alt",
  "option",
  "meta",
  "command",
  "cmd",
  "super",
  "win",
  "fn",
  "function",
]);

/** Modifier keycaps on macOS: glyph plus a short name, as in the menu bar. */
const MAC_MODIFIERS: Record<string, string> = {
  option: "⌥ Opt",
  alt: "⌥ Opt",
  command: "⌘ Cmd",
  cmd: "⌘ Cmd",
  meta: "⌘ Cmd",
  super: "⌘ Cmd",
  shift: "⇧ Shift",
  ctrl: "⌃ Ctrl",
  control: "⌃ Ctrl",
};

/** The same keys with their whole names, where there is room to teach them. */
const MAC_MODIFIER_NAMES: Record<string, string> = {
  option: "⌥ Option",
  alt: "⌥ Option",
  command: "⌘ Command",
  cmd: "⌘ Command",
  meta: "⌘ Command",
  super: "⌘ Command",
  shift: "⇧ Shift",
  ctrl: "⌃ Control",
  control: "⌃ Control",
};

/** The keys of a binding, lowercased with left/right sides dropped. */
export const keyParts = (binding: string): string[] =>
  binding
    .split("+")
    .map((part) =>
      part
        .trim()
        .toLowerCase()
        .replace(/_(left|right)$/, ""),
    )
    .filter(Boolean);

/** Push to talk also goes hands-free on a double-tap of the same
    modifiers or a standalone middle or side mouse button. */
export const doubleTapsToLatch = (binding: string): boolean => {
  // The shortcut recorder saves the canonical handy-keys button names.
  if (/^mouse(middle|x1|x2)$/i.test(binding.trim())) return true;
  const parts = keyParts(binding);
  return parts.length > 0 && parts.every((part) => MODIFIER_TOKENS.has(part));
};

/** One keycap label per key ("⌥ Opt" on macOS, "Alt" elsewhere). `full`
    spells out macOS modifiers ("⌥ Option"). */
export const keycapLabels = (
  binding: string,
  os: OSType,
  full = false,
): string[] =>
  binding
    .split("+")
    .filter((part) => part.trim())
    .map((part) => {
      const raw = part.trim().toLowerCase();
      const side = raw.match(/_(left|right)$/)?.[1];
      const mac =
        os === "macos" &&
        (full ? MAC_MODIFIER_NAMES : MAC_MODIFIERS)[
          raw.replace(/_(left|right)$/, "")
        ];
      if (!mac) return formatKeyCombination(part, os);
      return side ? `${side === "left" ? "Left" : "Right"} ${mac}` : mac;
    });

/** The set shortcuts among `slots`, in slot order. */
export const setShortcuts = (
  settings: AppSettings | null,
  slots: readonly string[],
): ShortcutBinding[] =>
  slots
    .map((id) => settings?.bindings?.[id])
    .filter((binding): binding is ShortcutBinding =>
      Boolean(binding?.current_binding.trim()),
    );

/** The shortcut to teach: the first Push to talk one, else the first Hands-free one. */
export const primaryShortcut = (
  settings: AppSettings | null,
): { binding: ShortcutBinding; holds: boolean } | null => {
  const hold = setShortcuts(settings, PUSH_TO_TALK_SLOTS)[0];
  if (hold) return { binding: hold, holds: true };
  const handsFree = setShortcuts(settings, HANDS_FREE_SLOTS)[0];
  return handsFree ? { binding: handsFree, holds: false } : null;
};

/** How a shortcut starts a dictation. */
export type Gesture = "hold" | "press" | "doubleTap";

/** A set shortcut and how it is used. */
export interface Taught {
  id: string;
  binding: ShortcutBinding;
  gesture: Gesture;
}

const firstSet = (
  settings: AppSettings | null,
  slots: readonly string[],
): Taught | undefined => {
  const id = slots.find((slot) =>
    settings?.bindings?.[slot]?.current_binding.trim(),
  );
  const binding = id ? settings?.bindings?.[id] : undefined;
  if (!id || !binding) return undefined;
  const hold = PUSH_TO_TALK_SLOTS.some((slot) => slot === id);
  return {
    id,
    binding,
    gesture: hold ? "hold" : binding.double_tap ? "doubleTap" : "press",
  };
};

/** The first Push to talk shortcut, and the first Hands-free one. */
export const dictationShortcuts = (settings: AppSettings | null) => ({
  hold: firstSet(settings, PUSH_TO_TALK_SLOTS),
  handsFree: firstSet(settings, HANDS_FREE_SLOTS),
});
