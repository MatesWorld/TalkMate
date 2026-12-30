// The Swift that remains draws with `Theme.swift`; the screens draw with `values.ts`. These
// tests read the Swift and fail when a value differs, so the two cannot drift while both exist.
import { expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

import { generate } from '../../scripts/gen-icons.mjs';
import { iconNames } from './icons';
import { capFor, categoryFor, heading, sans } from './type';
import { colors, corner, defaultCategory, fonts, readableWidth, shadows, textSizes } from './values';

const ios = join(import.meta.dir, '../../..');
const theme = readFileSync(join(ios, 'TalkMateApp/Screens/Theme.swift'), 'utf8');

/** A block of Swift from its opening line to the brace that closes it, at `indent` spaces. */
function block(source: string, opening: string, indent = 0): string {
  const start = source.indexOf(opening);
  if (start < 0) throw new Error(`Theme.swift no longer has: ${opening}`);
  return source.slice(start, source.indexOf(`\n${' '.repeat(indent)}}`, start));
}

const hex = (value: string) => `#${value.toLowerCase()}`;
const rgb = (value: string) => [0, 2, 4].map((at) => parseInt(value.slice(at, at + 2), 16)).join(',');

const lightInk = theme.match(/func lightInk\(_ alpha: CGFloat\) -> UIColor \{\s*UIColor\(hex: 0x([0-9A-F]{6})\)\.withAlphaComponent\(alpha\)/)?.[1];
if (!lightInk) throw new Error('Cannot read the lightInk base from Theme.swift');
const lightInkRGB = rgb(lightInk);

/** One `UIColor` expression from `Palette`, as the CSS colour `values.ts` writes. */
function uiColor(swift: string): string {
  let match: RegExpMatchArray | null;
  if ((match = swift.match(/^lightInk\(([\d.]+)\)$/))) return `rgba(${lightInkRGB},${Number(match[1])})`;
  if ((match = swift.match(/^UIColor\(hex: 0x([0-9A-F]{6})\)$/))) return hex(match[1]!);
  if ((match = swift.match(/^UIColor\(hex: 0x([0-9A-F]{6})\)\.withAlphaComponent\(([\d.]+)\)$/)))
    return `rgba(${rgb(match[1]!)},${Number(match[2])})`;
  if ((match = swift.match(/^UIColor\(white: ([01]), alpha: ([\d.]+)\)$/)))
    return `rgba(${match[1] === '1' ? '255,255,255' : '0,0,0'},${Number(match[2])})`;
  throw new Error(`A colour this test cannot read: ${swift}`);
}

function swiftPalette(): Record<string, [string, string]> {
  const palette: Record<string, [string, string]> = {};
  for (const line of block(theme, 'enum Palette {').split('\n')) {
    const declared = line.match(/^    static let (\w+) = (.+)$/);
    if (!declared) continue;
    const [, name, value] = declared;
    if (!name || !value) throw new Error(`Cannot read Palette declaration: ${line}`);
    let match: RegExpMatchArray | null;
    if ((match = value.match(/^dynamic\(0x([0-9A-F]{6}), 0x([0-9A-F]{6})\)$/)))
      palette[name] = [hex(match[1]!), hex(match[2]!)];
    else if ((match = value.match(/^dynamic\(light: (.+), dark: (.+)\)$/)))
      palette[name] = [uiColor(match[1]!), uiColor(match[2]!)];
    else if ((match = value.match(/^Color\(uiColor: (.+)\)$/)))
      palette[name] = [uiColor(match[1]!), uiColor(match[1]!)];
    else if (/^\w+$/.test(value) && palette[value]) palette[name] = palette[value];
    else throw new Error(`A Palette line this test cannot read: ${line.trim()}`);
  }
  return palette;
}

test('every Palette colour has the same light and dark value', () => {
  expect(colors as Record<string, readonly [string, string]>).toEqual(swiftPalette());
});

test('the corners are the same', () => {
  const swift = Object.fromEntries(
    [...block(theme, 'enum Corner {').matchAll(/static let (\w+): CGFloat = (\d+)/g)].map(([, name, size]) => [
      name,
      Number(size),
    ]),
  );
  expect(corner as Record<string, number>).toEqual(swift);
});

test('the text styles start from the same sizes', () => {
  const sizes = block(theme, 'var pointSize: CGFloat {', 4);
  const swift: Record<string, number> = { body: Number(sizes.match(/default: (\d+)/)![1]) };
  for (const [, name, size] of sizes.matchAll(/case \.(\w+): (\d+)/g)) swift[name!] = Number(size);
  // SwiftUI's names for two of the styles differ from React Native's.
  const names: Record<string, string> = { title1: 'title', caption1: 'caption', headline: 'body' };
  for (const [style, table] of Object.entries(textSizes)) {
    expect(table[defaultCategory] as number, style).toBe(swift[names[style] ?? style]!);
    expect(table, style).toHaveLength(12);
  }
});

test('the fonts are the ones Theme.swift names', () => {
  for (const name of Object.values(fonts)) expect(theme).toContain(`"${name}"`);
});

test('the shadows and the readable width are the same', () => {
  const swift = (name: string) =>
    [
      ...block(theme, `func ${name}() -> some View {`, 4).matchAll(
        /shadow\(color: Palette\.(\w+), radius: (\d+), y: (\d+)\)/g,
      ),
    ].map(([, color, radius, y]) => ({
      color,
      radius: Number(radius),
      y: Number(y),
    }));
  expect(shadows.dialog as unknown).toEqual(swift('dialogShadow'));
  expect(shadows.popup as unknown).toEqual(swift('popupShadow'));
  expect(theme).toContain(`frame(maxWidth: ${readableWidth}, alignment: .leading)`);
});

test('type follows the type table and Apple’s sizes', () => {
  expect(sans('subheadline', 'medium')).toEqual({ family: 'Inter-Medium', size: 15, ramp: 'subheadline' });
  expect(heading('pageTitle').size).toBeCloseTo(26);
  expect(heading('dialogHeading').size).toBeCloseTo(24);
  // A page title stops at the second accessibility size: 48pt of the large title's 34.
  expect(capFor('largeTitle', 'accessibility2')).toBeCloseTo(48 / 34);
  expect(categoryFor(1)).toBe(defaultCategory);
  expect(categoryFor(3.571)).toBe(11);
});

test('the generated icons are up to date', () => {
  const current = readFileSync(join(import.meta.dir, 'icons.generated.ts'), 'utf8');
  expect(current === generate(), 'Run `bun scripts/gen-icons.mjs`').toBe(true);
});

test('the icon names are the ones Swift has, each with a drawing', () => {
  const swift = readFileSync(join(ios, 'TalkMateKeyboard/Icons.swift'), 'utf8');
  const cases = block(swift, 'enum IconName: String, CaseIterable {')
    .split('\n')
    .filter((line) => /^\s+case \w/.test(line))
    .join(',');
  const names = [...cases.replace(/case /g, '').matchAll(/(\w+)(?: = "([\w-]+)")?/g)].map(
    ([, name, raw]) => raw ?? name!,
  );
  expect([...iconNames].sort() as string[]).toEqual(names.sort());
  const generated = readFileSync(join(import.meta.dir, 'icons.generated.ts'), 'utf8');
  for (const name of iconNames) expect(generated, name).toContain(`'${name}': `);
});
