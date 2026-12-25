// The web render has no app behind it, so its bridge answers from the contract's examples.
import examples from '../../contract/examples.json';
import { createMockTransport } from './mock';

export const mock = createMockTransport(examples);
export const appTransport = mock.transport;

// For the screenshot script and for trying things in the browser's console.
(globalThis as { talkmateMock?: typeof mock }).talkmateMock = mock;
