import { useState } from 'react';
import { StyleSheet, View } from 'react-native';

import type { Dictation } from '../../../contract/bridge';
import { corner, heading, palette, sans, wash } from '../../theme';
import { Backdrop, Icon, Press, Txt } from '../../ui';

/** Like the desktop's permission banner: shown until the keyboard has run with Full Access. */
export function SetupBanner({ onFix }: { onFix: () => void }) {
  return (
    <Press onPress={onFix} style={styles.setup}>
      <Icon name="warning" size={20} color={palette.warning} />
      <Txt font={sans('subheadline', 'medium')} style={styles.fill}>
        Keyboard setup needed
      </Txt>
      <Txt font={sans('subheadline', 'semibold')} color={palette.accent} style={styles.underlined}>
        Fix
      </Txt>
    </Press>
  );
}

/** Status lines that only restate what the card already shows. */
const quietStatus = new Set(['Ready', 'Done', 'Download models to begin', 'Downloading models', 'Cancelled']);

/**
 * "TalkMate's ready to listen" on the desktop's backdrop, with where to dictate: the TalkMate
 * keyboard. Before the models are in, it offers their download instead.
 */
export function HeroCard({
  dictation,
  onDownload,
  onCancel,
}: {
  dictation: Dictation;
  onDownload: () => void;
  onCancel: () => void;
}) {
  const { ready, progress, status, downloadSize } = dictation;
  return (
    <View style={styles.hero}>
      <Backdrop name="home" />
      <Txt font={heading('homeHeading')} color={palette.onInk} accessibilityRole="header">
        {ready ? 'TalkMate’s ready to listen' : progress !== null ? 'Getting ready…' : 'Get TalkMate ready'}
      </Txt>
      {ready ? (
        <Txt font={sans('subheadline')} color={wash('onInk', 0.72)}>
          Tap{' '}
          <Txt font={sans('subheadline', 'semibold')} color={palette.onInk}>
            Talk
          </Txt>{' '}
          on the TalkMate keyboard and speak
        </Txt>
      ) : (
        <>
          {progress !== null ? (
            <>
              <HeroProgress value={progress} />
              <OnInkButton title="Cancel" onPress={onCancel} />
            </>
          ) : (
            <OnInkButton title={`Download · ${downloadSize}`} onPress={onDownload} />
          )}
          {quietStatus.has(status) ? null : (
            <Txt font={sans('footnote', 'medium')} color={palette.onInk}>
              {status}
            </Txt>
          )}
        </>
      )}
    </View>
  );
}

/** The download's bar on the backdrop, where the kit's own track would not show. */
function HeroProgress({ value }: { value: number }) {
  const share = Math.max(0, Math.min(1, value));
  return (
    <View
      style={styles.track}
      accessible
      accessibilityRole="progressbar"
      accessibilityValue={{ min: 0, max: 100, now: Math.round(share * 100) }}
    >
      <View style={[styles.progress, { width: `${share * 100}%` }]} />
    </View>
  );
}

/** The desktop hero's outlined button on the dark backdrop. */
function OnInkButton({ title, onPress }: { title: string; onPress: () => void }) {
  const [held, setHeld] = useState(false);
  return (
    <Press
      feel="plain"
      shrink
      dim={1}
      onPress={onPress}
      onPressIn={() => setHeld(true)}
      onPressOut={() => setHeld(false)}
      style={[styles.onInk, held && styles.onInkHeld]}
    >
      <Txt font={sans('subheadline', 'medium')} color={palette.onInk}>
        {title}
      </Txt>
    </Press>
  );
}

const styles = StyleSheet.create({
  fill: { flex: 1 },
  underlined: { textDecorationLine: 'underline' },
  setup: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 8,
    minHeight: 48,
    paddingLeft: 12,
    paddingRight: 16,
    paddingVertical: 12,
    backgroundColor: wash('warning', 0.1),
    borderWidth: 1,
    borderColor: wash('warning', 0.4),
    borderRadius: corner.card,
    borderCurve: 'continuous',
  },
  hero: {
    minHeight: 190,
    padding: 24,
    gap: 16,
    alignItems: 'flex-start',
    justifyContent: 'center',
    borderRadius: corner.banner,
    borderCurve: 'continuous',
    overflow: 'hidden',
  },
  track: { alignSelf: 'stretch', height: 4, borderRadius: 2, backgroundColor: wash('onInk', 0.2), overflow: 'hidden' },
  progress: { height: 4, borderRadius: 2, backgroundColor: palette.onInk },
  onInk: {
    minHeight: 38,
    paddingHorizontal: 16,
    paddingVertical: 9,
    justifyContent: 'center',
    borderWidth: 1,
    borderColor: wash('onInk', 0.3),
    borderRadius: corner.control,
    borderCurve: 'continuous',
  },
  onInkHeld: { backgroundColor: wash('onInk', 0.12) },
});
