// The words of the Settings pages that depend on a value, as plain functions.
import type { Dictation, ModelCard, Settings, WholeLine } from '../../../contract/bridge';

/** `SettingsSummary.notDownloaded` in TalkMateCore. */
export const notDownloaded = 'Not downloaded';

export const stepsLeftText = (steps: number) => (steps === 1 ? '1 step left' : `${steps} steps left`);

/** The Devices row: the computers this device syncs with directly. */
export function devicesSummary(names: readonly string[]): string {
  if (names.length === 0) return 'None';
  return names.length === 1 ? names[0]! : `${names.length} computers`;
}

/** The Your AI row: whose keys are saved. */
export const savedKeysSummary = (names: readonly string[]) => (names.length === 0 ? 'None' : names.join(', '));

/** The Computer row. */
export function computerSummary(computer: Settings['computer']): string {
  if (!computer) return 'Not connected';
  return computer.inUse ? computer.name : 'Off';
}

/** The AI Text Cleanup row. */
export const cleanupSummary = (settings: Pick<Settings, 'usesSmart' | 'cleanupSummary'>) =>
  settings.usesSmart ? 'Gemini Smart' : settings.cleanupSummary;

/** `CleanupStyle.title`, as the keyboard names the styles. */
export const styleTitles = { 'semi-casual': 'very casual', 'semi-formal': 'Casual', formal: 'Formal.' } as const;

/** What S1-mini makes of `spoken` in each style, to show the difference between styles. */
export const styleSamples = {
  'semi-casual': "um so I'm gonna be late. can we move the meeting to Thursday?",
  'semi-formal': "So I'm going to be late. Can we move the meeting to Thursday?",
  formal: 'So I am going to be late. Can we move the meeting to Thursday?',
} as const;

/** The writing styles, in the order they are offered. */
export const styles = ['semi-casual', 'semi-formal', 'formal'] as const;

export const formats = [
  { id: 'general', title: 'General' },
  { id: 'email', title: 'Email' },
] as const;

export const keyboardGroupTitles = { typing: 'Typing', gestures: 'Gestures', feedback: 'Feedback' } as const;

/** A share from 0 to 1 as a whole percentage: "35%". */
export const percent = (share: number) => `${Math.round(Math.max(0, Math.min(1, share)) * 100)}%`;

/** The app's line about the models, when it says why the download or installation failed. */
export function downloadProblem(dictation: Pick<Dictation, 'status' | 'progress'>): string | null {
  if (dictation.progress !== null) return null;
  const failed = ['Check your connection', 'Not enough free storage', 'Model'].some((start) =>
    dictation.status.startsWith(start),
  );
  return failed ? dictation.status : null;
}

type CardState = Pick<ModelCard, 'runsInKeyboard' | 'download' | 'installed' | 'size' | 'backs' | 'deletable'>;

/** The line under a model's name: its size, or what its download is doing. */
export function modelState(card: CardState, device: string): string {
  if (!card.runsInKeyboard) return `Not available on this ${device}`;
  if (card.download && card.download.failure === null) return `Downloading ${percent(card.download.progress)}`;
  if (card.download?.failure) return card.download.failure;
  if (!card.installed) return `${card.size} · ${notDownloaded}`;
  return card.backs ? `${card.size} · Used if ${card.backs} fails` : card.size;
}

/** What a model card's corner does: stop its download, download it, delete it, or nothing. */
export function modelCorner(card: CardState): 'stop' | 'download' | 'delete' | null {
  if (card.download && card.download.failure === null) return 'stop';
  if (!card.installed) return card.runsInKeyboard ? 'download' : null;
  return card.deletable ? 'delete' : null;
}

/** Whether Smart context autocorrect shows its model's state under its switch. */
export const wholeLineShowsModel = (line: Pick<WholeLine, 'on' | 'state'>) =>
  line.state !== 'unsupported' && (line.on || line.state !== 'notDownloaded');

/** What the model's download is doing. Nothing once the model is ready. */
export function wholeLineStatus(line: Pick<WholeLine, 'state' | 'failure' | 'sizeText'>): string | null {
  switch (line.state) {
    case 'downloading':
      return 'Downloading…';
    case 'preparing':
      return 'Preparing model…';
    case 'failed':
      return line.failure;
    case 'ready':
      return null;
    default:
      return `${notDownloaded} · ${line.sizeText}`;
  }
}

export const removeModelTitle = (line: Pick<WholeLine, 'installedSizeText'>) =>
  line.installedSizeText ? `Remove model (${line.installedSizeText})` : 'Remove model';

/** What each bundled notice is about, for its row and page in About › Acknowledgements. */
const noticeTitles: Record<string, string> = {
  'Emoji-index.txt': 'Emoji index',
  'FluidAudio-LICENSE.txt': 'FluidAudio',
  'Hex-LICENSE.txt': 'Hex',
  'Icons-LICENSES.txt': 'Icons',
  'Inter-LICENSE.md': 'Inter',
  'Keyboard-data.txt': 'Keyboard data',
  'Lingoboard.txt': 'Lingoboard',
  'NemoTextProcessing-LICENSE.md': 'NeMo Text Processing',
  'Newsreader-LICENSE.md': 'Newsreader',
  'NoteEditor-LICENSES.txt': 'Note editor',
  'Rust-LICENSES.txt': 'Rust libraries',
  'Screens-LICENSES.txt': 'Screen components',
  'Typing-context-model.txt': 'Typing context model',
  'Typing-model.txt': 'Typing model',
  'Unicode-LICENSE.txt': 'Unicode',
  'cleanup-LICENSE': 'S1-mini licence',
  'cleanup-README.txt': 'S1-mini details',
  'cohere-transcribe-2-LICENSE.txt': 'Cohere Transcribe 2 licence',
  'cohere-transcribe-2-NOTICE.txt': 'Cohere Transcribe 2 notice',
  'fastcluster-LICENSE.md': 'fastcluster',
  'fluid-speech-pro-LICENSE.txt': 'Fluid Speech Pro licence',
  'fluid-speech-pro-NOTICE.txt': 'Fluid Speech Pro notice',
  'json-LICENSE.txt': 'JSON for Modern C++',
  'llama.cpp-LICENSE.txt': 'llama.cpp',
  'minidictate-01-LICENSE': 'MiniDictate 01 licence',
  'minidictate-01-NOTICE': 'MiniDictate 01 notice',
  'vbx-LICENSE.md': 'VBx',
};

/** A notice's plain name. A newer app can ship one these screens don't know yet, which keeps its file name. */
export const noticeTitle = (file: string) => noticeTitles[file] ?? file;
