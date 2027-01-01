// Every shared component on one page, for the web render's screenshots (`scripts/screenshots.mjs`)
// and for a look on a device. Not a screen of the app.
import { useState } from 'react';
import { StyleSheet, View } from 'react-native';

import { useSnapshot } from '../bridge';
import { page, sheet, useNav } from '../nav';
import type { Routes } from '../nav';
import { iconNames, palette, sans } from '../theme';
import {
  AccentSwitch,
  ActionRow,
  AttentionCard,
  Backdrop,
  Card,
  CollectionCount,
  CollectionHeader,
  CollectionRow,
  CompactButton,
  Divider,
  EditorBoxButton,
  EditorField,
  EditorInput,
  EditorSheet,
  EmptyState,
  Eyebrow,
  FailureView,
  FlowLayout,
  Icon,
  IconButton,
  IconTile,
  LinkRow,
  LoadState,
  MappedRow,
  NavRow,
  OnInkChip,
  PageTitle,
  PrimaryButton,
  ProgressBar,
  PromoBanner,
  PromoReopenChip,
  Screen,
  SecondaryButton,
  SegmentedChoice,
  SettingPicker,
  SettingsCard,
  SettingsSection,
  Sheet,
  SmallSecondaryButton,
  surface,
  ToastView,
  Txt,
  UndoBannerView,
  Wordmark,
} from '../ui';
import type { CollectionOrder } from '../ui';

type GalleryRoutes = { gallery: undefined; page: undefined; editor: { term: string } | undefined; sheet: undefined };

const styleOptions = [
  { id: 'semi-casual', title: 'very casual' },
  { id: 'semi-formal', title: 'Casual' },
  { id: 'formal', title: 'Formal.' },
] as const;

const keepOptions = [
  { id: 'never', title: 'Never' },
  { id: 'day', title: '24h', spoken: '24 hours' },
  { id: 'week', title: '7 days' },
  { id: 'forever', title: 'Forever' },
] as const;

function Part({ title, children }: { title: string; children: React.ReactNode }) {
  return (
    <View style={styles.part}>
      <Txt font={sans('caption1', 'bold')} color={palette.warning}>
        {title}
      </Txt>
      {children}
    </View>
  );
}

function GalleryPage() {
  const nav = useNav<GalleryRoutes>();
  const vocabulary = useSnapshot('vocabulary.list', { changed: 'vocabulary.changed' });
  const [query, setQuery] = useState('');
  const [order, setOrder] = useState<CollectionOrder>('newest');
  const [promo, setPromo] = useState(true);
  const [on, setOn] = useState(true);
  const [style, setStyle] = useState<(typeof styleOptions)[number]['id']>('semi-formal');
  const [keep, setKeep] = useState<(typeof keepOptions)[number]['id']>('day');

  if (!vocabulary.data) return <LoadState of={[vocabulary]} />;
  return (
    <Screen>
      <PageTitle
        title="Vocabulary"
        action="New word"
        compactAction="New"
        onAdd={() => nav.open('editor', { term: '' })}
      />
      {promo ? (
        <PromoBanner
          backdrop="vocabulary"
          title="Add names, jargon and acronyms"
          onClose={() => setPromo(false)}
        >
          <FlowLayout>
            {['TalkMate', 'ChatGPT', 'Reddit', 'iOS'].map((term) => (
              <OnInkChip key={term} text={term} />
            ))}
          </FlowLayout>
        </PromoBanner>
      ) : null}
      <PromoReopenChip label="Show more about Vocabulary" onShow={() => setPromo(true)} />
      <CollectionHeader
        prompt="Search your vocabulary"
        query={query}
        onQuery={setQuery}
        order={order}
        onOrder={setOrder}
      />
      <CollectionCount text={`${vocabulary.data.terms.length} terms`} />
      <Card>
        {vocabulary.data.terms.map((term, index) => (
          <View key={term.id}>
            {index > 0 ? <Divider /> : null}
            <CollectionRow name={term.term} onEdit={() => nav.open('editor', { term: term.term })} onDelete={() => {}}>
              <Txt font={sans('subheadline', 'medium')}>{term.term}</Txt>
              {term.aliases.length > 0 ? (
                <Txt font={sans('footnote')} color={palette.muted} lines={1}>
                  {term.aliases.join(', ')}
                </Txt>
              ) : null}
            </CollectionRow>
          </View>
        ))}
        <Divider />
        <CollectionRow name="brb" onEdit={() => {}} onDelete={() => {}}>
          <MappedRow lead="brb" trail="Be right back" />
        </CollectionRow>
        <Divider />
        <CollectionRow name="my address" onEdit={() => {}} onDelete={() => {}}>
          <MappedRow lead="my address" trail="12 Meadow Lane, Springfield" typedVersion="addr" />
        </CollectionRow>
      </Card>
      <EmptyState title="No words yet" icon="book" />
      <EmptyState title="No matching words" />

      <Part title="Buttons">
        <PrimaryButton title="Download models" wide onPress={() => nav.open('page')} />
        <View style={styles.line}>
          <PrimaryButton title="Save" />
          <PrimaryButton title="Save" disabled />
          <PrimaryButton title="Yes, delete it" danger />
        </View>
        <View style={styles.line}>
          <SecondaryButton title="Cancel" />
          <SecondaryButton title="New note" icon="add" />
          <SmallSecondaryButton title="Add key" />
          <CompactButton title="Download" />
          <CompactButton title="Cancel" quiet />
          <IconButton icon="delete" size={20} label="Delete" color={palette.muted} />
        </View>
      </Part>

      <Part title="Attention card">
        <AttentionCard icon="arrow-download" action={<CompactButton title="Download" />}>
          <Txt font={sans('subheadline', 'semibold')}>Download models</Txt>
          <Txt font={sans('footnote')} color={palette.muted}>
            1.2 GB
          </Txt>
        </AttentionCard>
        <AttentionCard icon="arrow-download" action={<CompactButton title="Cancel" quiet />}>
          <Txt font={sans('subheadline', 'semibold')}>Downloading models</Txt>
          <View style={styles.progress}>
            <ProgressBar value={0.4} label="Downloading models" />
          </View>
        </AttentionCard>
      </Part>

      <Part title="Settings">
        <SettingsCard title="Dictation">
          <NavRow icon="mic" title="Speech model" value="Cohere Transcribe 2 Nano" onPress={() => nav.open('sheet')} />
          <NavRow icon="laptop" title="Computer" value="Not reachable" warning onPress={() => nav.open('page')} />
          <AccentSwitch label="Auto-send" value={on} onChange={setOn} />
          <AccentSwitch
            accessibilityLabel="Full stop"
            label={
              <View>
                <Txt>Full stop</Txt>
                <Txt font={sans('footnote')} color={palette.muted}>
                  End each dictation with a full stop.
                </Txt>
              </View>
            }
            value={false}
            onChange={() => {}}
          />
          <AccentSwitch label="Spoken formatting" value disabled onChange={() => {}} />
          <SettingPicker label="Writing style" value={style} options={styleOptions} onChange={setStyle} />
          <LinkRow title="Privacy policy" icon="open" onPress={() => {}} />
          <LinkRow title="Acknowledgements" icon="chevron-right" onPress={() => nav.open('page')} />
          <ActionRow title="Forget computer" color={palette.error} onPress={() => {}} />
        </SettingsCard>
        <SettingsSection title="Keep recordings">
          <SegmentedChoice value={keep} options={keepOptions} onChange={setKeep} />
        </SettingsSection>
      </Part>

      <Part title="Small pieces">
        <View style={styles.line}>
          <IconTile icon="keyboard" />
          <Wordmark />
          <Eyebrow text="Eyebrow" />
        </View>
      </Part>

      <Part title="Editor fields">
        <EditorField label="When I say" hint="Say it as you would in a sentence.">
          <EditorInput label="When I say" value="my address" onChangeText={() => {}} />
          <EditorBoxButton icon="keyboard" size={18} label="Type something shorter" onPress={() => {}} />
        </EditorField>
        <EditorField label="Insert this instead">
          <EditorInput label="Insert this instead" placeholder="What TalkMate types" />
        </EditorField>
      </Part>

      <Part title="Undo banner">
        <View style={styles.undo}>
          <UndoBannerView offer={{ key: { kind: 'word', id: 'w' }, text: 'Deleted “TalkMate”' }} onUndo={() => {}} />
        </View>
      </Part>

      <Part title="Toast">
        <View style={styles.undo}>
          <ToastView text="Copied" />
        </View>
      </Part>

      <Part title="Backdrops">
        <View style={styles.line}>
          {(['home', 'notes', 'shortcuts', 'vocabulary'] as const).map((name) => (
            <View key={name} style={styles.backdrop}>
              <Backdrop name={name} />
            </View>
          ))}
        </View>
      </Part>

      <Part title="A page that did not load">
        <View style={styles.failure}>
          <FailureView onRetry={() => {}} />
        </View>
      </Part>

      <Part title="Icons">
        <FlowLayout spacing={10}>
          {iconNames.map((name) => (
            <Icon key={name} name={name} size={20} />
          ))}
        </FlowLayout>
        <FlowLayout spacing={10}>
          {iconNames.map((name) => (
            <Icon key={name} name={name} size={16} filled color={palette.muted} />
          ))}
        </FlowLayout>
      </Part>
    </Screen>
  );
}

/** A pushed page under a navigation bar. */
function PushedPage() {
  const settings = useSnapshot('settings.get', { changed: 'settings.changed' });
  if (!settings.data) return <LoadState of={[settings]} />;
  return (
    <Screen gap={24}>
      <SettingsCard>
        <NavRow title="Speech model" value={settings.data.speechTitle} onPress={() => {}} />
        <AccentSwitch label="Auto-send" value={settings.data.autoSend} onChange={() => {}} />
      </SettingsCard>
    </Screen>
  );
}

/** An editor sheet, as Add word. */
function EditorExample({ term = 'TalkMate' }: { term?: string }) {
  const [text, setText] = useState(term);
  const [error, setError] = useState<string | null>(term ? 'TalkMate is already in your vocabulary.' : null);
  return (
    <EditorSheet
      action={term ? 'Save' : 'Add word'}
      canSave={text.trim().length > 0}
      error={error}
      onSave={() => (setError('TalkMate is already in your vocabulary.'), false)}
    >
      <EditorField label="Word">
        <EditorInput label="Word" value={text} onChangeText={setText} autoFocus={false} />
      </EditorField>
      <AccentSwitch label="Correct a misspelling" value={false} onChange={() => {}} />
    </EditorSheet>
  );
}

/** A sheet that is not an editor. */
function SheetExample() {
  return (
    <Sheet>
      <Eyebrow text="On this iPhone" />
      <Card style={styles.sheetCard}>
        <Txt font={sans('body', 'semibold')}>Cohere Transcribe 2 Nano</Txt>
        <Txt color={palette.secondary}>Fast and accurate for everyday dictation.</Txt>
      </Card>
    </Sheet>
  );
}

const routes: Routes<GalleryRoutes> = {
  gallery: page(GalleryPage, { header: false }),
  page: page(PushedPage, { title: 'Dictation' }),
  editor: sheet<GalleryRoutes['editor']>(EditorExample, {
    title: (params) => (params?.term === '' ? 'Add word' : 'Edit word'),
  }),
  sheet: sheet(SheetExample, { title: 'Speech model' }),
};

export const Gallery = surface('gallery', routes, 'gallery');

const styles = StyleSheet.create({
  part: { gap: 12, marginTop: 16 },
  line: { flexDirection: 'row', flexWrap: 'wrap', alignItems: 'center', gap: 12 },
  progress: { marginTop: 6 },
  undo: { height: 72 },
  backdrop: { width: 150, height: 90, borderRadius: 16, overflow: 'hidden' },
  failure: { height: 220, borderRadius: 12, overflow: 'hidden' },
  sheetCard: { padding: 14, gap: 6 },
});
