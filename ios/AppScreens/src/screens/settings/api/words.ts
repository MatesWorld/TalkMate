// The words of Settings › API keys that depend on a value (`APIKeysView.swift`).
import type { API } from '../../../../contract/bridge';

type Provider = API['providers'][number];

/** What a saved key is used for now. Gemini Smart does both jobs, so no other key is in use for either. */
export function keyUse(choice: API['choice'], provider: Provider['id']): string {
  if (choice.usesSmart) return provider === 'gemini' ? 'Used for speech and cleanup' : 'Not in use';
  const uses = (['speech', 'cleanup'] as const).filter((kind) => choice[kind] === provider);
  return uses.length === 0 ? 'Not in use' : `Used for ${uses.join(' and ')}`;
}

/** The line under a provider's name: what its saved key does, or what a key would be for. */
export function keyLine(
  api: Pick<API, 'choice'> & { saved: readonly Provider['id'][] },
  provider: Pick<Provider, 'id' | 'transcribes'>,
): string {
  if (api.saved.includes(provider.id)) return `Key saved · ${keyUse(api.choice, provider.id)}`;
  return provider.transcribes ? 'Speech and cleanup' : 'Cleanup';
}
