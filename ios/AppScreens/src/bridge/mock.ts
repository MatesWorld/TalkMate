// A stand-in for the app, answering from `contract/examples.json`: the web render's bridge,
// and a fake app for tests. It holds no logic; a call gets the example written for it.
import type { Transport } from './client';

type Examples = {
  methods: Record<string, { params?: unknown; result?: unknown }[]>;
  events: Record<string, unknown[]>;
};

const same = (a: unknown, b: unknown) => JSON.stringify(a ?? null) === JSON.stringify(b ?? null);

export function createMockTransport(examples: Examples) {
  let receive: (json: string) => void = () => {};
  /** Every request made, for a test or the harness to look at. */
  const requests: { m: string; p?: unknown }[] = [];
  /** Answers that take the place of the examples: `answers['settings.get'] = {…}`. */
  const answers: Record<string, unknown> = {};

  const transport: Transport = {
    send(json) {
      const request = JSON.parse(json) as { id: number; m: string; p?: unknown };
      requests.push({ m: request.m, p: request.p });
      const list = examples.methods[request.m];
      // The example asked with the same parameters, or else the first one.
      const example = list?.find((item) => same(item.params, request.p)) ?? list?.[0];
      const response =
        request.m in answers
          ? { t: 'res', id: request.id, ok: true, r: answers[request.m] }
          : example
            ? { t: 'res', id: request.id, ok: true, r: example.result }
            : { t: 'res', id: request.id, ok: false, e: { code: 'unknown_method' } };
      // Later, as the app's answer is.
      setTimeout(() => receive(JSON.stringify(response)), 0);
    },
    listen(listener) {
      receive = listener;
      return () => {
        receive = () => {};
      };
    },
  };

  return {
    transport,
    requests,
    answers,
    /** Sends an event as the app would. Without a payload, the event's first example. */
    emit(name: string, payload: unknown = examples.events[name]?.[0]) {
      receive(JSON.stringify({ t: 'evt', n: name, p: payload ?? undefined }));
    },
  };
}
