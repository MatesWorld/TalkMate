import { expect, test } from 'bun:test';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';

import {
  cleanupSummary,
  computerSummary,
  devicesSummary,
  downloadProblem,
  modelCorner,
  modelState,
  noticeTitle,
  percent,
  removeModelTitle,
  savedKeysSummary,
  stepsLeftText,
  wholeLineShowsModel,
  wholeLineStatus,
} from './words';

test('overview rows', () => {
  expect(stepsLeftText(1)).toBe('1 step left');
  expect(stepsLeftText(2)).toBe('2 steps left');
  expect(devicesSummary([])).toBe('None');
  expect(devicesSummary(['Studio PC'])).toBe('Studio PC');
  expect(devicesSummary(['A', 'B', 'C'])).toBe('3 computers');
  expect(savedKeysSummary([])).toBe('None');
  expect(savedKeysSummary(['OpenAI', 'Claude'])).toBe('OpenAI, Claude');
  expect(computerSummary(null)).toBe('Not connected');
  expect(computerSummary({ name: 'Mac', inUse: true })).toBe('Mac');
  expect(computerSummary({ name: 'Mac', inUse: false })).toBe('Off');
  expect(cleanupSummary({ usesSmart: true, cleanupSummary: 'Off' })).toBe('Gemini Smart');
  expect(cleanupSummary({ usesSmart: false, cleanupSummary: 'Lite' })).toBe('Lite');
});

test('the download says why it failed, only while it is not running', () => {
  expect(downloadProblem({ status: 'Check your connection', progress: null })).toBe('Check your connection');
  expect(downloadProblem({ status: 'Model could not be installed', progress: null })).toBe(
    'Model could not be installed',
  );
  expect(downloadProblem({ status: 'Check your connection', progress: 0.2 })).toBeNull();
  expect(downloadProblem({ status: 'Ready', progress: null })).toBeNull();
});

const card = { runsInKeyboard: true, download: null, installed: true, size: '480 MB', backs: null, deletable: false };

test('model card state', () => {
  expect(percent(0.349)).toBe('35%');
  expect(modelState(card, 'iPhone')).toBe('480 MB');
  expect(modelState({ ...card, backs: 'OpenAI' }, 'iPhone')).toBe('480 MB · Used if OpenAI fails');
  expect(modelState({ ...card, installed: false }, 'iPhone')).toBe('480 MB · Not downloaded');
  expect(modelState({ ...card, installed: false, download: { progress: 0.35, failure: null } }, 'iPhone')).toBe(
    'Downloading 35%',
  );
  expect(modelState({ ...card, installed: false, download: { progress: 0.1, failure: 'No space' } }, 'iPhone')).toBe(
    'No space',
  );
  expect(modelState({ ...card, runsInKeyboard: false, installed: false }, 'iPad')).toBe('Not available on this iPad');
});

test('model card corner', () => {
  expect(modelCorner(card)).toBeNull();
  expect(modelCorner({ ...card, deletable: true })).toBe('delete');
  expect(modelCorner({ ...card, installed: false })).toBe('download');
  expect(modelCorner({ ...card, installed: false, runsInKeyboard: false })).toBeNull();
  expect(modelCorner({ ...card, installed: false, download: { progress: 0.3, failure: null } })).toBe('stop');
  // A failed download can be started again.
  expect(modelCorner({ ...card, installed: false, download: { progress: 0.3, failure: 'No' } })).toBe('download');
});

test('smart context autocorrect', () => {
  expect(wholeLineShowsModel({ on: false, state: 'notDownloaded' })).toBe(false);
  expect(wholeLineShowsModel({ on: true, state: 'notDownloaded' })).toBe(true);
  expect(wholeLineShowsModel({ on: false, state: 'ready' })).toBe(true);
  expect(wholeLineShowsModel({ on: false, state: 'failed' })).toBe(true);
  expect(wholeLineShowsModel({ on: true, state: 'unsupported' })).toBe(false);
  const line = { failure: null, sizeText: '210 MB' };
  expect(wholeLineStatus({ ...line, state: 'notDownloaded' })).toBe('Not downloaded · 210 MB');
  expect(wholeLineStatus({ ...line, state: 'downloading' })).toBe('Downloading…');
  expect(wholeLineStatus({ ...line, state: 'preparing' })).toBe('Preparing model…');
  expect(wholeLineStatus({ ...line, state: 'ready' })).toBe('Ready');
  expect(wholeLineStatus({ ...line, state: 'failed', failure: 'Check your connection' })).toBe('Check your connection');
  expect(removeModelTitle({ installedSizeText: '212 MB' })).toBe('Remove model (212 MB)');
  expect(removeModelTitle({ installedSizeText: null })).toBe('Remove model');
});

test('every notice in the app has a plain name', () => {
  const files = readdirSync(join(import.meta.dir, '../../../../Resources/Notices'));
  expect(files.length).toBeGreaterThan(0);
  expect(files.filter((file) => noticeTitle(file) === file)).toEqual([]);
  expect(new Set(files.map(noticeTitle)).size).toBe(files.length);
});
