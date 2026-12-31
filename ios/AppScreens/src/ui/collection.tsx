// The pieces shared by Notes, Vocabulary and Shortcuts (`CollectionViews.swift`): the title with
// its "New …" button, the search row with sort, a dismissible promo, and a card of rows.
import { useState } from 'react';
import { StyleSheet, TextInput, View } from 'react-native';
import Svg, { Rect } from 'react-native-svg';

import {
  card,
  corner,
  heading,
  onInkChip,
  onInkTile,
  palette,
  sans,
  useCompactWidth,
  useIsPad,
  useTextSize,
} from '../theme';
import type { IconName } from '../theme';
import { Backdrop, Eyebrow } from './basics';
import type { BackdropName } from './basics';
import { IconButton } from './buttons';
import { Icon } from './Icon';
import { Menu } from './Menu';
import { collectionOrders } from './order';
import type { CollectionOrder } from './order';
import { Press } from './Press';
import { Txt, useFaceStyle } from './Txt';

/**
 * A page's title, lined up with the cards below it. A collection page puts its quiet "New …"
 * button on the same line. It stands in for the navigation bar's large title.
 */
export function PageTitle({
  title,
  action,
  compactAction,
  onAdd,
}: {
  title: string;
  /** What the button adds, such as "New shortcut". Without it the title stands alone. */
  action?: string;
  /** The button's words where the title leaves no room for `action`, as on an iPhone. */
  compactAction?: string;
  onAdd?: () => void;
}) {
  const compact = useCompactWidth();
  // Accessibility text sizes need the width for the title, so the button keeps only its plus.
  const wordless = useTextSize().accessibility;
  // The largest size at which the longest title and its button still share an iPhone's line.
  const cap = 'accessibility2';
  return (
    <View style={styles.pageTitle}>
      {/* 26pt, whole at the default text size. Larger text shrinks it only as far as the line needs. */}
      <Txt font={heading('pageTitle')} cap={cap} lines={1} shrink={0.7} accessibilityRole="header" style={styles.fill}>
        {title}
      </Txt>
      {action ? (
        // A finger-sized target around the slim button.
        <Press onPress={onAdd} accessibilityLabel={action} style={styles.newTarget}>
          <View style={[styles.newButton, card(corner.control), { paddingRight: wordless ? 10 : 14 }]}>
            <Icon name="add" size={16} cap={cap} />
            {wordless ? null : (
              <Txt font={sans('subheadline', 'medium')} cap={cap}>
                {compact ? (compactAction ?? action) : action}
              </Txt>
            )}
          </View>
        </Press>
      ) : null}
    </View>
  );
}

export function CollectionHeader({
  prompt,
  query,
  onQuery,
  order,
  onOrder,
}: {
  prompt: string;
  query: string;
  onQuery: (query: string) => void;
  order: CollectionOrder;
  onOrder: (order: CollectionOrder) => void;
}) {
  return (
    <View style={styles.header}>
      <SearchField prompt={prompt} text={query} onText={onQuery} />
      <Menu options={collectionOrders} value={order} onChange={onOrder} accessibilityLabel="Sort">
        <View style={[styles.tool, styles.toolTile]}>
          <Icon name="arrow-sort" size={18} color={palette.secondary} />
        </View>
      </Menu>
    </View>
  );
}

/** The count over a collection's list, such as "3 shortcuts". */
export function CollectionCount({ text }: { text: string }) {
  return (
    <View style={styles.count}>
      <Eyebrow text={text} />
    </View>
  );
}

/** The boxed search field: a magnifying glass and the words, 44pt tall. */
export function SearchField({
  prompt,
  text,
  onText,
}: {
  prompt: string;
  text: string;
  onText: (text: string) => void;
}) {
  const face = useFaceStyle(sans('subheadline'));
  return (
    <View style={[styles.search, styles.toolTile]}>
      <Icon name="search" size={17} color={palette.muted} />
      <TextInput
        value={text}
        onChangeText={onText}
        placeholder={prompt}
        placeholderTextColor={palette.muted}
        accessibilityLabel={prompt}
        autoCapitalize="none"
        autoCorrect={false}
        returnKeyType="search"
        selectionColor={palette.accent}
        cursorColor={palette.accent}
        maxFontSizeMultiplier={face.maxFontSizeMultiplier}
        {...{ dynamicTypeRamp: face.dynamicTypeRamp }}
        style={[face.style, styles.searchInput]}
      />
      {text ? (
        // A finger-sized target that leaves the field's layout alone.
        <Press feel="icon" onPress={() => onText('')} hitSlop={13} accessibilityLabel="Clear search">
          <Icon name="dismiss-circle" size={18} color={palette.whisper} />
        </Press>
      ) : null}
    </View>
  );
}

/** The promo over a backdrop, closed with ✕ and reopened from the chip in its place. */
export function PromoBanner({
  backdrop,
  title,
  onClose,
  children,
}: {
  backdrop: BackdropName;
  /** A string, or `Txt` pieces for a title with the wordmark in it. */
  title: React.ReactNode;
  onClose: () => void;
  children?: React.ReactNode;
}) {
  return (
    <View style={styles.promo}>
      <Backdrop name={backdrop} />
      <View style={styles.promoTop}>
        <Txt font={heading('promoHeading')} color={palette.onInk} accessibilityRole="header" style={styles.fill}>
          {title}
        </Txt>
        {/* A finger-sized target around the tile, which stays where it is. */}
        <Press feel="icon" onPress={onClose} hitSlop={5} accessibilityLabel="Hide" style={styles.promoClose}>
          <Icon name="dismiss" size={14} color={palette.onInk} />
        </Press>
      </View>
      {children ? <View style={styles.promoContent}>{children}</View> : null}
    </View>
  );
}

/** The dashed chip that brings a hidden promo back. */
export function PromoReopenChip({ label, onShow }: { label: string; onShow: () => void }) {
  const [size, setSize] = useState<{ width: number; height: number } | null>(null);
  return (
    // A finger-sized target around the slim chip.
    <Press onPress={onShow} hitSlop={{ top: 5, bottom: 5 }} style={styles.chipWrap}>
      <View style={styles.reopen} onLayout={(event) => setSize(event.nativeEvent.layout)}>
        {size ? (
          // React Native's dashed border has no dash lengths, so the outline is drawn.
          <Svg width={size.width} height={size.height} style={StyleSheet.absoluteFill}>
            <Rect
              x={0.5}
              y={0.5}
              width={size.width - 1}
              height={size.height - 1}
              rx={corner.control - 0.5}
              fill="none"
              stroke={palette.borderSubtle}
              strokeWidth={1}
              strokeDasharray="4 3"
            />
          </Svg>
        ) : null}
        <Icon name="info" size={15} color={palette.muted} />
        <Txt font={sans('footnote', 'medium')} color={palette.muted}>
          {label}
        </Txt>
      </View>
    </Press>
  );
}

/** A translucent chip on a backdrop, such as an example term. */
export function OnInkChip({ text }: { text: string }) {
  return (
    <View style={styles.inkChip}>
      <Txt font={sans('subheadline', 'medium')} color={palette.onInk} lines={1}>
        {text}
      </Txt>
    </View>
  );
}

/** One row of a collection card: tap to edit, with the bin and, on iPad, the pencil. */
export function CollectionRow({
  name,
  onEdit,
  onDelete,
  children,
}: {
  /** Names the row for VoiceOver: "Edit TalkMate". */
  name: string;
  onEdit: () => void;
  onDelete: () => void;
  children: React.ReactNode;
}) {
  // On a phone the whole row opens the editor, so the words get the pencil's room.
  const pad = useIsPad();
  return (
    <View style={styles.row}>
      <Press feel="plain" dim={0.6} onPress={onEdit} style={styles.rowLabel}>
        {children}
      </Press>
      {/* Finger-sized targets side by side. The row's trailing space is smaller by what they
          add, so the bin stays in line with the card's padding. */}
      {pad ? <IconButton icon="edit" size={17} label={`Edit ${name}`} onPress={onEdit} /> : null}
      <IconButton icon="delete" size={17} label={`Delete ${name}`} onPress={onDelete} />
    </View>
  );
}

/** A row's two columns either side of an arrow, so every row in a list lines up. */
export function MappedRow({
  lead,
  trail,
  typedVersion,
}: {
  lead: string;
  trail: string;
  typedVersion?: string | null;
}) {
  const pad = useIsPad();
  const large = useTextSize().accessibility;
  if (large) {
    return (
      <View style={styles.mappedLarge}>
        <Txt font={sans('subheadline', 'medium')} lines={2}>
          {lead}
        </Txt>
        {typedVersion ? (
          <View style={styles.typed} accessible accessibilityLabel={`When I type, ${typedVersion}`}>
            <Icon name="keyboard" size={12} color={palette.secondary} />
            <Txt font={sans('footnote')} color={palette.secondary} lines={1} style={styles.shrinks}>
              {typedVersion}
            </Txt>
          </View>
        ) : null}
        <View style={styles.mapped}>
          <Icon name="arrow-right" size={13} color={palette.whisper} />
          <Txt font={sans('subheadline')} color={palette.secondary} lines={2} style={styles.fill}>
            {trail}
          </Txt>
        </View>
      </View>
    );
  }
  return (
    <View style={styles.mapped}>
      <View style={[pad ? styles.fill : styles.lead, typedVersion && pad ? styles.mappedPad : styles.mappedPhone]}>
        <Txt font={sans('subheadline', 'medium')} lines={1} style={styles.shrinks}>
          {lead}
        </Txt>
        {typedVersion ? (
          <View
            style={[styles.typed, pad && styles.typedPad]}
            accessible
            accessibilityLabel={`When I type, ${typedVersion}`}
          >
            <Icon name="keyboard" size={12} color={palette.secondary} />
            <Txt font={sans('footnote')} color={palette.secondary} lines={1} style={styles.shrinks}>
              {typedVersion}
            </Txt>
          </View>
        ) : null}
      </View>
      <Icon name="arrow-right" size={13} color={palette.whisper} />
      <Txt font={sans('subheadline')} color={palette.secondary} lines={1} style={pad ? styles.fill : styles.trail}>
        {trail}
      </Txt>
    </View>
  );
}

/** The quiet line for a list with nothing to show, with an icon when it never had anything. */
export function EmptyState({ title, icon }: { title: string; icon?: IconName }) {
  return (
    <View style={styles.empty}>
      {icon ? (
        <View style={styles.emptyTile}>
          <Icon name={icon} size={22} color={palette.secondary} />
        </View>
      ) : null}
      <Txt font={sans('subheadline')} color={palette.muted} align="center">
        {title}
      </Txt>
    </View>
  );
}

/** Lays children left to right, wrapping to new lines, for chips. */
export function FlowLayout({ spacing = 8, children }: { spacing?: number; children: React.ReactNode }) {
  return <View style={[styles.flow, { gap: spacing }]}>{children}</View>;
}

const styles = StyleSheet.create({
  fill: { flex: 1 },
  shrinks: { flexShrink: 1 },
  pageTitle: { flexDirection: 'row', alignItems: 'center', gap: 12, minHeight: 44, marginTop: 12 },
  newTarget: { paddingVertical: 4 },
  newButton: { flexDirection: 'row', alignItems: 'center', gap: 6, minHeight: 36, paddingLeft: 10 },
  header: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  tool: { width: 44, height: 44, alignItems: 'center', justifyContent: 'center' },
  toolTile: {
    backgroundColor: palette.field,
    borderWidth: 1,
    borderColor: palette.borderStrong,
    borderRadius: corner.control,
    borderCurve: 'continuous',
  },
  count: { paddingHorizontal: 4, paddingTop: 4, marginBottom: -8 },
  search: {
    flex: 1,
    minWidth: 0,
    flexDirection: 'row',
    alignItems: 'center',
    gap: 8,
    minHeight: 44,
    paddingHorizontal: 12,
  },
  searchInput: { flex: 1, minWidth: 0, color: palette.text, paddingVertical: 0 },
  promo: { padding: 20, gap: 12, borderRadius: corner.banner, borderCurve: 'continuous', overflow: 'hidden' },
  promoTop: { flexDirection: 'row', alignItems: 'flex-start', gap: 8 },
  promoClose: {
    width: 34,
    height: 34,
    alignItems: 'center',
    justifyContent: 'center',
    backgroundColor: onInkTile,
    borderRadius: corner.control,
    borderCurve: 'continuous',
  },
  promoContent: { paddingTop: 8 },
  chipWrap: { alignSelf: 'flex-start' },
  reopen: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 6,
    minHeight: 34,
    paddingLeft: 10,
    paddingRight: 14,
    paddingVertical: 6,
  },
  inkChip: {
    minHeight: 44,
    paddingHorizontal: 16,
    paddingVertical: 10,
    justifyContent: 'center',
    backgroundColor: onInkChip,
    borderRadius: corner.control,
    borderCurve: 'continuous',
  },
  row: {
    flexDirection: 'row',
    alignItems: 'center',
    minHeight: 62,
    paddingLeft: 16,
    paddingRight: 2,
    paddingVertical: 4,
  },
  rowLabel: { flex: 1, minHeight: 54, justifyContent: 'center', marginRight: 2 },
  // Accessibility text sizes put what is inserted under what is said.
  mappedLarge: { gap: 4, paddingVertical: 8 },
  // A phone gives what is inserted more of the row.
  lead: { flex: 2 },
  trail: { flex: 3 },
  mapped: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  mappedPhone: { gap: 1, alignItems: 'flex-start' },
  mappedPad: { flexDirection: 'row', alignItems: 'center', gap: 6 },
  typed: { flexDirection: 'row', alignItems: 'center', gap: 4, flexShrink: 1 },
  typedPad: { paddingHorizontal: 6, paddingVertical: 2, backgroundColor: palette.tile, borderRadius: corner.small },
  empty: { alignItems: 'center', paddingVertical: 48 },
  emptyTile: {
    width: 48,
    height: 48,
    alignItems: 'center',
    justifyContent: 'center',
    marginBottom: 14,
    backgroundColor: palette.tile,
    borderRadius: corner.card,
    borderCurve: 'continuous',
  },
  flow: { flexDirection: 'row', flexWrap: 'wrap' },
});
