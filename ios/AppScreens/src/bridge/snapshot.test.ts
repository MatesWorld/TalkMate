import { expect, test } from 'bun:test';

import examples from '../../contract/examples.json';
import { createBridge } from './client';
import { createMockTransport } from './mock';
import { ask, watchSnapshot } from './snapshot';

const settle = () => new Promise((done) => setTimeout(done, 5));

function fakeApp() {
  const app = createMockTransport(examples);
  return { app, bridge: createBridge(app.transport, 50) };
}

test('it listens before it asks, and the event carries the new value', async () => {
  const { app, bridge } = fakeApp();
  const order: string[] = [];
  const spied = {
    call: ((...args: Parameters<typeof bridge.call>) => (
      order.push('call'),
      bridge.call(...args)
    )) as typeof bridge.call,
    on: ((...args: Parameters<typeof bridge.on>) => (order.push('on'), bridge.on(...args))) as typeof bridge.on,
  };
  const watch = watchSnapshot({ bridge: spied, get: 'settings.get', changed: 'settings.changed' });
  const stop = watch.start();
  expect(order).toEqual(['on', 'call']);
  expect(watch.state().data).toBeUndefined();
  await settle();
  const first = watch.state().data!;
  expect(first).toEqual(examples.methods['settings.get'][0]!.result as typeof first);
  app.emit('settings.changed', { ...first, autoSend: !first.autoSend });
  expect(watch.state().data!.autoSend).toBe(!first.autoSend);
  stop();
});

test('the first value comes from what the surface was started with', () => {
  const { bridge } = fakeApp();
  const first = examples.methods['vocabulary.list'][0]!.result;
  const watch = watchSnapshot({ bridge, get: 'vocabulary.list', first });
  expect(watch.state()).toEqual({ data: first, failed: false });
});

test('an answer that arrives after the screen has gone is ignored', async () => {
  const { bridge } = fakeApp();
  const watch = watchSnapshot({ bridge, get: 'settings.get', changed: 'settings.changed' });
  watch.start()();
  await settle();
  expect(watch.state().data).toBeUndefined();
});

test('an older answer never replaces a newer value', async () => {
  const { app, bridge } = fakeApp();
  const watch = watchSnapshot({ bridge, get: 'settings.get', changed: 'settings.changed' });
  const stop = watch.start();
  const newer = { ...(examples.methods['settings.get'][0]!.result as object), speechTitle: 'Newer' };
  // The event arrives while the first answer is still on its way.
  app.emit('settings.changed', newer);
  await settle();
  expect(watch.state().data!.speechTitle).toBe('Newer');
  stop();
});

test('an event without the value asks again', async () => {
  const { app, bridge } = fakeApp();
  const watch = watchSnapshot({ bridge, get: 'history.list', changed: 'history.changed', from: () => ask });
  const stop = watch.start();
  await settle();
  app.emit('history.changed');
  await settle();
  expect(app.requests.filter((request) => request.m === 'history.list')).toHaveLength(2);
  stop();
});

test('no answer is a plain failure, and retry asks again', async () => {
  const app = createMockTransport(examples);
  let requests = 0;
  const bridge = createBridge({
    ...app.transport,
    send(json) {
      if (++requests > 1) app.transport.send(json);
    },
  }, 10);
  const watch = watchSnapshot({ bridge, get: 'settings.get' });
  const stop = watch.start();
  await new Promise((done) => setTimeout(done, 20));
  expect(watch.state()).toEqual({ data: undefined, failed: true });
  expect(requests).toBe(1);
  watch.retry();
  expect(watch.state().failed).toBe(false);
  expect(requests).toBe(2);
  await settle();
  expect(watch.state()).toMatchObject({ data: examples.methods['settings.get'][0]!.result, failed: false });
  stop();
});
