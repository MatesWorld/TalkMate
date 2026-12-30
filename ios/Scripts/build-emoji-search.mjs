// Run with Node when refreshing Hex's emoji data. Only the combined search vocabulary ships
// alongside the existing English catalog. The keyboard never downloads a language pack.
import { readFileSync, writeFileSync } from 'node:fs';

const revision = '49bd2e3dcaf9284f87bc151b0b66c0c43543c7d7';
const resources = new URL('../Packages/TalkMateCore/Sources/TalkMateCore/Resources/', import.meta.url);
const entries = [];
const words = new Map();

function add(word, id, score) {
  if (!word) return;
  // Accept the same spellings the keyboard can type without holding a key.
  word = word.replaceAll('ß', 'ss').replaceAll('ø', 'o').replaceAll('æ', 'ae');
  if (!words.has(word)) words.set(word, new Map());
  const matches = words.get(word);
  matches.set(id, Math.max(matches.get(id) ?? 0, score));
}

for (const language of ['en', 'es', 'de', 'nb']) {
  const file = `emoji-index-${language}.txt`;
  const data = language === 'en' ? readFileSync(new URL(file, resources), 'utf8') :
    await fetch(`https://raw.githubusercontent.com/anomalyco/hex/${revision}/ios/HEXShared/FullKeyboard/Emoji/${file}`)
      .then(response => {
        if (!response.ok) throw new Error(`${file}: HTTP ${response.status}`);
        return response.text();
      });
  let index = 0;
  for (const line of data.split('\n')) {
    const [type, key, value, , , , , search] = line.split('\t');
    if (type === 'E') {
      if (language === 'en') entries.push(key);
      if (entries[index] !== key) throw new Error(`Catalog mismatch at ${key} in ${file}`);
      const [name, keywords] = search.split('|');
      for (const word of keywords.split(' ')) add(word, index, 1);
      name.split(' ').forEach((word, position) => add(word, index, position === 0 ? 3 : 2));
      index++;
    } else if (type === 'W' || type === 'P') {
      // Keep phrases separate so a search for "red" doesn't boost every multi-word
      // name starting with "red", but "red h" can prefer "red heart".
      for (const pair of value.split(',')) {
        const [id, weight] = pair.split(':').map(Number);
        if (weight >= 0.85) add(type === 'P' ? '=' + key : key, id, 3 + weight);
      }
    }
  }
  if (!index || index !== entries.length) throw new Error(`Incomplete catalog in ${file}`);
}

// The red heart has a two-word name, and "Herz" alone also names the playing-card suit.
const heart = entries.indexOf('❤️');
if (heart < 0) throw new Error('Missing red heart in emoji catalog');
for (const word of ['corazon', 'herz', 'hjerte']) add(word, heart, 4.2);

// Same entry:weight format as the English index, sorted for binary prefix lookup.
const lines = [...words.keys()].sort().map(word => {
  const hits = [...words.get(word)].map(([id, score]) => `${id}:${score}`);
  return `${word}\t${hits.join(',')}`;
});
writeFileSync(new URL('emoji-search.txt', resources), lines.join('\n') + '\n');
