export type OSType = "macos" | "windows" | "linux" | "unknown";

/**
 * Capitalize a key name for display (e.g. "space" -> "Space", "f1" -> "F1")
 */
const capitalizeKey = (key: string): string => {
  // fn key: keep lowercase
  if (key === "fn") return "fn";
  // Function keys: f1 -> F1
  if (/^f\d+$/.test(key)) return key.toUpperCase();
  // Single char: a -> A
  if (key.length === 1) return key.toUpperCase();
  // Multi-word: capitalize first letter of each word
  return key.replace(/\b\w/g, (c) => c.toUpperCase());
};

/** The logo key's names, which Windows users know as the Windows key. */
const LOGO_KEYS = new Set(["super", "meta", "win"]);

/** A key's display name on `os`, e.g. "super" -> "Win" on Windows. */
const keyName = (key: string, os: OSType): string =>
  os === "windows" && LOGO_KEYS.has(key) ? "Win" : capitalizeKey(key);

/**
 * Format a single key part for display.
 * Handles _left/_right suffixes and capitalizes names.
 * e.g. "shift_left" -> "Left Shift", "option" -> "Option", "space" -> "Space"
 */
const formatKeyPart = (part: string, os: OSType): string => {
  const trimmed = part.trim();
  if (!trimmed) return "";

  if (trimmed.endsWith("_left")) {
    const name = trimmed.slice(0, -5);
    return `Left ${keyName(name, os)}`;
  }
  if (trimmed.endsWith("_right")) {
    const name = trimmed.slice(0, -6);
    return `Right ${keyName(name, os)}`;
  }

  return keyName(trimmed, os);
};

/**
 * Get a display-friendly key combination string
 * Formats raw hotkey strings like "option_left+shift+space" into
 * human-readable form like "Left Option + Shift + Space"
 */
export const formatKeyCombination = (
  combination: string,
  os: OSType,
): string => {
  if (!combination) return "";
  return combination
    .split("+")
    .map((part) => formatKeyPart(part, os))
    .join(" + ");
};
