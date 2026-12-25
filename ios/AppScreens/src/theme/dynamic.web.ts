import type { ColorValue } from 'react-native';

// The web render has no dynamic colours, so each one becomes a CSS variable that follows the
// browser's light or dark setting.
const names = new Map<string, string>();
let sheet: HTMLStyleElement | null = null;

export function dynamic(light: string, dark: string): ColorValue {
  const key = `${light}|${dark}`;
  let name = names.get(key);
  if (!name) {
    name = `--tm-${names.size}`;
    names.set(key, name);
    if (!sheet) {
      sheet = document.createElement('style');
      document.head.appendChild(sheet);
    }
    sheet.textContent += `:root{${name}:${light}}@media (prefers-color-scheme:dark){:root{${name}:${dark}}}`;
  }
  return `var(${name})`;
}
