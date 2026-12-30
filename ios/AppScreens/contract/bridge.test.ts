import { expect, test } from 'bun:test';
import { z } from 'zod';

import { events, methods, type EventName, type Method } from './bridge';
import examples from './examples.json';

// The same file is read by the Swift package's tests and by the web harness's mock bridge.
type Example = { params?: unknown; result?: unknown };
const methodExamples = examples.methods as Record<string, Example[]>;
const eventExamples = examples.events as Record<string, unknown[]>;

/** Parses, and fails on a key the schema does not know: the Swift side would send or expect it. */
function matches(schema: z.ZodType, value: unknown, where: string) {
  const parsed = schema.safeParse(value);
  if (!parsed.success) throw new Error(`${where}: ${z.prettifyError(parsed.error)}`);
  expect(parsed.data, where).toEqual(value as never);
}

test('the examples cover exactly the contract’s methods and events', () => {
  expect(Object.keys(methodExamples).sort()).toEqual(Object.keys(methods).sort());
  expect(Object.keys(eventExamples).sort()).toEqual(Object.keys(events).sort());
  for (const list of [...Object.values(methodExamples), ...Object.values(eventExamples)]) {
    expect(list.length).toBeGreaterThan(0);
  }
});

test('every method example matches its schemas', () => {
  for (const name of Object.keys(methods) as Method[]) {
    methodExamples[name]!.forEach((example, index) => {
      matches(methods[name].params, example.params, `${name}[${index}].params`);
      matches(methods[name].result, example.result, `${name}[${index}].result`);
    });
  }
});

test('every event example matches its schema', () => {
  for (const name of Object.keys(events) as EventName[]) {
    eventExamples[name]!.forEach((payload, index) => {
      // An event without a payload is written as null in the examples.
      matches(events[name], payload ?? undefined, `${name}[${index}]`);
    });
  }
});

test('a result never leaves a field out', () => {
  const optional = (schema: z.ZodType, path: string): string[] => {
    if (schema instanceof z.ZodOptional) return [path];
    if (schema instanceof z.ZodNullable) return optional(schema.unwrap() as z.ZodType, path);
    if (schema instanceof z.ZodArray) return optional(schema.element as z.ZodType, `${path}[]`);
    if (schema instanceof z.ZodRecord) return optional(schema.valueType as z.ZodType, `${path}{}`);
    if (schema instanceof z.ZodObject) {
      return Object.entries(schema.shape).flatMap(([key, field]) => optional(field as z.ZodType, `${path}.${key}`));
    }
    return [];
  };
  const found = [
    ...Object.entries(methods).flatMap(([name, shape]) => optional(shape.result, name)),
    ...Object.entries(events).flatMap(([name, schema]) => optional(schema, name)),
  ];
  expect(found).toEqual([]);
});

test('app.openURL takes https links only', () => {
  const { params } = methods['app.openURL'];
  expect(params.safeParse({ url: 'https://gettalkmate.com/privacy' }).success).toBe(true);
  for (const url of ['http://gettalkmate.com', 'javascript:alert(1)', 'talkmate://pair?v=2', 'file:///etc/hosts', 'gettalkmate.com', '']) {
    expect(params.safeParse({ url }).success, url).toBe(false);
  }
});

test('no method or event is named for a secret', () => {
  const names = JSON.stringify(examples).toLowerCase();
  for (const word of ['apikey', 'api_key', 'token":', 'password', 'session":', 'pairingcode', 'fingerprint']) {
    expect(names.includes(word), word).toBe(false);
  }
});

test('a model import keeps the picker busy in both the initial list and subsequent changes', () => {
  const lists = examples.methods['models.list'].map(({ result }) => result);
  const changes = examples.events['models.changed'].flatMap(({ speech, cleanup }) => [speech, cleanup]);
  for (const models of [...lists, ...changes]) {
    if (models.importing) expect(models.busy).toBe(true);
  }
});
