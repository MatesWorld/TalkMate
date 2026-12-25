import { addMessageListener, sendMessage } from 'expo-brownfield';

import type { Transport } from './client';

/** The real link to the app: one JSON text under the `talkmate` key, each way. */
export const appTransport: Transport = {
  send: (json) => sendMessage({ talkmate: json }),
  listen: (receive) => {
    const subscription = addMessageListener((message) => {
      const json = (message as { talkmate?: unknown }).talkmate;
      if (typeof json === 'string') receive(json);
    });
    return () => subscription.remove();
  },
};
