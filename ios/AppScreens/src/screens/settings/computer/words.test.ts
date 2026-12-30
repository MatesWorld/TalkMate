import { expect, test } from 'bun:test';

import { Computer } from '../../../../contract/bridge';
import examples from '../../../../contract/examples.json';
import { computerStatus, modelAction, modelState, pairingProblem, pickerOptions, showsShared } from './words';

test('the computer’s row says whether it answers, unless it is off', () => {
  expect(computerStatus({ inUse: false, reachable: null })).toBe('Off');
  expect(computerStatus({ inUse: true, reachable: null })).toBeNull();
  expect(computerStatus({ inUse: true, reachable: true })).toBe('Connected');
  expect(computerStatus({ inUse: true, reachable: false })).toBe('Not reachable now');
});

test('a paired computer shows its own settings only when the app supplies them', () => {
  const connected = Computer.parse(examples.methods['computer.get'][0]!.result);
  expect(connected.computer).not.toBeNull();
  expect(computerStatus(connected)).toBe('Connected');
  expect(showsShared(connected.shared)).toBe(true);
  expect(connected.shared?.speech).toBeDefined();

  // ComputerHandler clears shared settings on losing contact and also clears reachability when off.
  const offline = { ...connected, reachable: false, shared: null };
  expect(computerStatus(offline)).toBe('Not reachable now');
  expect(showsShared(offline.shared)).toBe(false);
  const off = { ...offline, inUse: false, reachable: null };
  expect(computerStatus(off)).toBe('Off');
  expect(showsShared(off.shared)).toBe(false);
  const waiting = { ...connected, shared: null };
  expect(computerStatus(waiting)).toBe('Connected');
  expect(showsShared(waiting.shared)).toBe(false);
});

test('names the owner’s API model and no model', () => {
  const options = pickerOptions({
    chosen: 'owner_api',
    options: [
      { id: 'owner_api', title: 'owner_api' },
      { id: '', title: '' },
      { id: 'minidictate_01', title: 'MiniDictate 01' },
    ],
  });
  expect(options.map((option) => option.title)).toEqual(['API model', 'None', 'MiniDictate 01']);
});

test('a pairing that failed says why, in the Computer page’s words', () => {
  expect(pairingProblem({ outcome: 'paired', name: 'Sam’s MacBook' }, 'iPhone')).toBeNull();
  expect(pairingProblem({ outcome: 'cancelled', name: null }, 'iPhone')).toBeNull();
  expect(pairingProblem({ outcome: 'noAnswer', name: 'Sam’s MacBook' }, 'iPad')).toBe(
    'Sam’s MacBook did not answer. Check that TalkMate is open on it, and that it is on the same Wi-Fi as this iPad.',
  );
  expect(pairingProblem({ outcome: 'failed', name: 'Sam’s MacBook' }, 'iPhone')).toBe(
    'TalkMate could not connect to Sam’s MacBook.',
  );
  expect(pairingProblem({ outcome: 'outdated', name: null }, 'iPhone')).toBe(
    'This code is out of date. Show a new code on your computer and scan it.',
  );
});

test('a model says its download, its use and its size', () => {
  const model = { downloading: null, size: '2.1 GB', inUse: false, installed: true };
  expect(modelState({ ...model, downloading: 0.5, installed: false }, 'en-US')).toBe('Downloading 50%');
  expect(modelState({ ...model, downloading: 0.125, installed: false }, 'en-US')).toBe('Downloading 12%');
  expect(modelState({ ...model, inUse: true })).toBe('In use · 2.1 GB');
  expect(modelState({ ...model, inUse: true, size: null })).toBe('In use');
  expect(modelState(model)).toBe('2.1 GB');
  expect(modelState({ ...model, size: null })).toBe('Downloaded');
  expect(modelState({ ...model, installed: false })).toBe('2.1 GB · Not downloaded');
  expect(modelState({ ...model, installed: false, size: null })).toBe('Not downloaded');
});

test('a model in use cannot be removed', () => {
  const model = { downloading: null, size: null, inUse: false, installed: true };
  expect(modelAction(model)).toBe('remove');
  expect(modelAction({ ...model, inUse: true })).toBeNull();
  expect(modelAction({ ...model, installed: false })).toBe('download');
  expect(modelAction({ ...model, installed: false, downloading: 0 })).toBe('stop');
});
