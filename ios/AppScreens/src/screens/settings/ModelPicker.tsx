// The model picker, as a sheet: one card per model with what it is good at, then ChatGPT for
// cleanup in a build that offers it, then one per API provider. One card is chosen among them all. Tapping an installed card switches to it. A
// card's corner downloads its model, stops that download, or deletes a model that isn't in use.
// While a provider is chosen, this device's own model stays saved and does the work if it fails.
import { StyleSheet, View } from 'react-native';
import Svg, { Circle } from 'react-native-svg';

import type { ModelCard, ModelKind } from '../../../contract/bridge';
import { useBridge, useSnapshot } from '../../bridge';
import { corner, palette, sans } from '../../theme';
import { Eyebrow, Icon, IconButton, LoadState, Press, Sheet, Txt } from '../../ui';
import { deletionMessage } from '../words/text';
import { ChatGPTCard } from './ChatGPTCard';
import { ChoiceCard, Radio, useChange } from './parts';
import { ProviderCard } from './ProviderCard';
import { modelCorner, modelState } from './words';

export const SpeechModelPicker = () => <ModelPicker kind="speech" />;
export const CleanupModelPicker = () => <ModelPicker kind="cleanup" />;

function ModelPicker({ kind }: { kind: ModelKind }) {
  const bridge = useBridge();
  const change = useChange();
  const models = useSnapshot('models.list', {
    params: { kind },
    changed: 'models.changed',
    from: (all) => all[kind],
  });
  const api = useSnapshot('api.get', { changed: 'api.changed' });
  const hello = useSnapshot('app.hello');
  if (!models.data || !api.data || !hello.data) return <LoadState of={[models, api, hello]} />;

  const { cards, busy } = models.data;
  const { device } = hello.data;
  return (
    <Sheet gap={24}>
      {api.data.computer ? (
        <Txt font={sans('footnote')} color={palette.muted} style={styles.inset}>
          Using {api.data.computer}
        </Txt>
      ) : null}
      <Section title={`On this ${device}`}>
        {cards.map((card) => (
          <ModelCardView
            key={card.id}
            card={card}
            device={device}
            busy={busy}
            // The app ignores a card it cannot switch to.
            onSelect={() => change(bridge.call('models.select', { kind, id: card.id }))}
            onStart={() => change(bridge.call('models.download', { kind, id: card.id }))}
            onCancel={() => change(bridge.call('models.cancelDownload'))}
            onDelete={() =>
              change(
                bridge.call('deletes.delete', {
                  kind: 'model',
                  id: card.id,
                  text: deletionMessage(card.title, 'model'),
                  modelKind: kind,
                }),
              )
            }
          />
        ))}
      </Section>
      <Press
        feel="plain"
        dim={0.6}
        disabledDim={0.5}
        disabled={busy}
        onPress={() => change(bridge.call('models.add', { kind }))}
        style={styles.add}
      >
        <Icon name="add" size={16} color={palette.accent} />
        <Txt font={sans('body')} color={palette.accent}>
          Add model
        </Txt>
      </Press>
      {kind === 'cleanup' && api.data.chatgpt ? (
        <Section title="With your ChatGPT subscription">
          <ChatGPTCard plan={api.data.chatgpt} />
        </Section>
      ) : null}
      <Section title="With your API key">
        {api.data.providers
          .filter((provider) => kind === 'cleanup' || provider.transcribes)
          .map((provider) => (
            <ProviderCard key={provider.id} provider={provider} kind={kind} api={api.data!} />
          ))}
      </Section>
    </Sheet>
  );
}

function Section({ title, children }: { title: string; children: React.ReactNode }) {
  return (
    <View style={styles.section}>
      <View style={styles.inset}>
        <Eyebrow text={title} header />
      </View>
      <View style={styles.cards}>{children}</View>
    </View>
  );
}

/**
 * One model: a radio, its name, its size or download state, its figures, and the corner
 * action. Only a model this device cannot run is faded.
 */
function ModelCardView({
  card,
  device,
  busy,
  onSelect,
  onStart,
  onCancel,
  onDelete,
}: {
  card: ModelCard;
  device: string;
  /** A download or import runs, so nothing else can start, switch or be deleted. */
  busy: boolean;
  onSelect: () => void;
  onStart: () => void;
  onCancel: () => void;
  onDelete: () => void;
}) {
  const action = modelCorner(card);
  return (
    <ChoiceCard selected={card.selected}>
      {/* Not disabled, which would grey out the model in use. */}
      <Press
        feel="plain"
        dim={0.6}
        onPress={onSelect}
        accessibilityState={{ selected: card.selected }}
      >
        <View style={[styles.card, !card.runsInKeyboard && styles.faded]}>
        <View style={styles.name}>
          <Radio selected={card.selected} />
          <Txt font={sans('body', 'semibold')} style={styles.fill}>
            {card.title}
          </Txt>
        </View>
        <View style={styles.state}>
          {card.recommended ? (
            <View style={styles.chip}>
              <Txt font={sans('caption2', 'medium')} color={palette.muted} lines={1}>
                Recommended
              </Txt>
            </View>
          ) : null}
          <Txt font={sans('footnote')} color={card.download?.failure ? palette.error : palette.muted} style={styles.shrinks}>
            {modelState(card, device)}
          </Txt>
        </View>
        {card.stats.length > 0 ? (
          <View style={styles.stats}>
            {card.stats.map(([label, figure]) => (
              <View key={label} style={styles.stat}>
                <Txt font={sans('footnote')} color={palette.secondary} style={styles.fill}>
                  {label}
                </Txt>
                <Txt font={sans('footnote')} color={palette.secondary} tabular>
                  {figure}
                </Txt>
              </View>
            ))}
          </View>
        ) : null}
        </View>
      </Press>
      <View style={styles.corner}>
        {action === 'stop' ? (
          <Press feel="icon" onPress={onCancel} accessibilityLabel={`Stop downloading ${card.title}`} style={styles.target}>
            <StopRing progress={card.download?.progress ?? 0} />
          </Press>
        ) : action === 'download' ? (
          <IconButton
            icon="arrow-download"
            size={20}
            color={palette.text}
            label={`Download ${card.title}`}
            disabled={busy}
            onPress={onStart}
          />
        ) : action === 'delete' ? (
          <IconButton
            icon="delete"
            size={20}
            color={palette.muted}
            label={`Delete ${card.title}`}
            disabled={busy}
            onPress={onDelete}
          />
        ) : null}
      </View>
    </ChoiceCard>
  );
}

/** A download's progress as a ring, around the square that stops it. */
function StopRing({ progress }: { progress: number }) {
  const radius = 11;
  const around = 2 * Math.PI * radius;
  const share = Math.max(0, Math.min(1, progress));
  return (
    <View style={styles.ring}>
      {/* The ring starts at the top. */}
      <Svg width={24} height={24} viewBox="0 0 24 24">
        <Circle cx={12} cy={12} r={radius} fill="none" stroke={palette.border} strokeWidth={2} />
        <Circle
          cx={12}
          cy={12}
          r={radius}
          fill="none"
          stroke={palette.accent}
          strokeWidth={2}
          strokeLinecap="round"
          strokeDasharray={[around * share, around]}
          transform="rotate(-90 12 12)"
        />
      </Svg>
      <View style={styles.square} />
    </View>
  );
}

const styles = StyleSheet.create({
  fill: { flex: 1 },
  shrinks: { flexShrink: 1 },
  inset: { paddingHorizontal: 4 },
  section: { gap: 8 },
  cards: { gap: 10 },
  add: { flexDirection: 'row', alignItems: 'center', alignSelf: 'flex-start', gap: 6, minHeight: 44 },
  card: { gap: 8, padding: 14 },
  faded: { opacity: 0.6 },
  // The name keeps clear of the corner's button.
  name: { flexDirection: 'row', alignItems: 'center', gap: 8, paddingRight: 36 },
  // The largest text leaves no room beside the chip, so the line goes under it.
  state: { flexDirection: 'row', flexWrap: 'wrap', alignItems: 'center', gap: 6, paddingLeft: 28 },
  chip: {
    flexShrink: 0,
    paddingHorizontal: 6,
    paddingVertical: 2,
    backgroundColor: palette.tile,
    borderRadius: corner.small,
    borderCurve: 'continuous',
  },
  stats: { gap: 4, paddingLeft: 28 },
  stat: { flexDirection: 'row', gap: 8 },
  corner: { position: 'absolute', top: 8, right: 8 },
  target: { width: 44, height: 44, alignItems: 'center', justifyContent: 'center' },
  ring: { width: 24, height: 24, alignItems: 'center', justifyContent: 'center' },
  square: { position: 'absolute', width: 8, height: 8, borderRadius: 2, backgroundColor: palette.text },
});
