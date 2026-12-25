import { expect, test } from 'bun:test';

import { BridgeError, createBridge, type Transport } from './client';

/** A transport whose other end is the test. */
function fakeApp() {
  const sent: any[] = [];
  let receive: (json: string) => void = () => {};
  const transport: Transport = {
    send: (json) => sent.push(JSON.parse(json)),
    listen: (listener) => {
      receive = listener;
      return () => {
        receive = () => {};
      };
    },
  };
  return { sent, transport, answer: (message: unknown) => receive(JSON.stringify(message)) };
}

test('a call is answered by the response with its id', async () => {
  const app = fakeApp();
  const bridge = createBridge(app.transport);
  const hello = bridge.call('app.hello');
  const ready = bridge.call('app.ready', { surface: 'proof', ms: 12 });
  expect(app.sent).toEqual([
    { t: 'req', id: 1, m: 'app.hello' },
    { t: 'req', id: 2, m: 'app.ready', p: { surface: 'proof', ms: 12 } },
  ]);
  app.answer({ t: 'res', id: 2, ok: true });
  app.answer({ t: 'res', id: 1, ok: true, r: { appVersion: '1.2', build: '7', idiom: 'phone', debug: true } });
  expect(await ready).toBeUndefined();
  expect((await hello).appVersion).toBe('1.2');
});

test('an error answer rejects with its code', async () => {
  const app = fakeApp();
  const bridge = createBridge(app.transport);
  const call = bridge.call('app.hello');
  app.answer({ t: 'res', id: 1, ok: false, e: { code: 'unknown_method' } });
  await expect(call).rejects.toEqual(new BridgeError('unknown_method'));
});

test('no answer rejects with timeout, and a late answer is ignored', async () => {
  const app = fakeApp();
  const bridge = createBridge(app.transport, 5);
  await expect(bridge.call('notes.list')).rejects.toEqual(new BridgeError('timeout'));
  app.answer({ t: 'res', id: 1, ok: true, r: {} });
});

test('a change waits as long as it takes', async () => {
  const app = fakeApp();
  const bridge = createBridge(app.transport, 5);
  const answer = bridge.call('devices.syncNow');
  await new Promise((resolve) => setTimeout(resolve, 20));
  app.answer({ t: 'res', id: 1, ok: true });
  await answer;
});

test('events reach their listeners until they stop', () => {
  const app = fakeApp();
  const bridge = createBridge(app.transport);
  const seen: unknown[] = [];
  const stop = bridge.on('settings.changed', (payload) => seen.push(payload));
  app.answer({ t: 'evt', n: 'settings.changed', p: { a: 1 } });
  app.answer({ t: 'evt', n: 'other', p: {} });
  app.answer('not an envelope');
  stop();
  app.answer({ t: 'evt', n: 'settings.changed', p: { a: 2 } });
  expect(seen).toEqual([{ a: 1 }]);
});
