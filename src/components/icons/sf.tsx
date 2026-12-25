import { createIcon } from "./Icon";
import * as glyphs from "./glyphs";

export type { IconComponent, IconProps } from "./Icon";

// One icon family across navigation, editors, menus, and overlays. Each icon
// has a default size; pass `size` to change it. Sidebar and Settings list
// icons are 20px, the size Fluent draws for. Icons inside buttons are 16px.

// ---- Navigation (20px; `filled` marks the selected item) ----
export const UsageIcon = createIcon(glyphs.histogram);
export const HouseIcon = createIcon(glyphs.home);
export const NotesIcon = createIcon(glyphs.noteEdit);
export const BookIcon = createIcon(glyphs.book);
export const BoltIcon = createIcon(glyphs.bolt);
export const GearshapeIcon = createIcon(glyphs.settings);
export const LifePreserverIcon = createIcon(glyphs.questionCircle);
export const SlidersIcon = createIcon(glyphs.options);
export const MicNavIcon = createIcon(glyphs.mic);
export const SparklesNavIcon = createIcon(glyphs.brainCircuit);
export const DevicesNavIcon = createIcon(glyphs.devices);
export const KeyboardIcon = createIcon(glyphs.keyboard);
export const ShieldIcon = createIcon(glyphs.lockClosed);
export const InfoNavIcon = createIcon(glyphs.info);
export const KeyIcon = createIcon(glyphs.key);
export const SignInNavIcon = createIcon(glyphs.arrowEnter);

// ---- Actions and marks (16px unless a size is given) ----
export const MagnifyingGlassIcon = createIcon(glyphs.search, 16);
export const MagnifyingGlassIconLarge = MagnifyingGlassIcon;
export const DocOnDocIcon = createIcon(glyphs.copy, 16);
export const PhotoIcon = createIcon(glyphs.image, 16);
export const SparklesIcon = createIcon(glyphs.sparkle, 16);
export const UndoIcon = createIcon(glyphs.undo, 16);
export const WarningIcon = createIcon(glyphs.warning, 20);
export const WarningSmallIcon = createIcon(glyphs.warning, 14);
export const SortIcon = createIcon(glyphs.sort, 16);
export const FilterIcon = createIcon(glyphs.filter, 16);
export const LightbulbIcon = createIcon(glyphs.lightbulb, 16);
export const XmarkIcon = createIcon(glyphs.dismiss, 16);
export const CheckmarkIcon = createIcon(glyphs.checkmark, 16);
export const FallbackXmarkIcon = createIcon(glyphs.dismiss, 11);
export const FallbackCheckmarkIcon = createIcon(glyphs.checkmark, 12);
export const InfoCircleIcon = createIcon(glyphs.info, 16);
export const InfoSmallIcon = createIcon(glyphs.info, 14);
export const PlusIcon = createIcon(glyphs.add, 16);
export const ProofingIcon = createIcon(glyphs.textProofingTools, 16);
export const ArrowRightIcon = createIcon(glyphs.arrowRight, 16);
export const ArrowRightIconSmall = ArrowRightIcon;
export const ArrowLeftIcon = createIcon(glyphs.arrowLeft, 16);
export const MicIcon = createIcon(glyphs.mic, 20);
export const MicOffIcon = createIcon(glyphs.micOff, 20);
export const ArrowTurnDownRightIcon = createIcon(glyphs.arrowTurnDownRight, 20);
export const GlobeIcon = createIcon(glyphs.globe, 14);
export const MemoryIcon = createIcon(glyphs.memory, 14);
export const DownloadIcon = createIcon(glyphs.arrowDownload, 14);
export const TrashIcon = createIcon(glyphs.trash, 14);
export const PencilIcon = createIcon(glyphs.edit, 16);
export const ComposeIcon = createIcon(glyphs.compose, 16);
export const HistoryIcon = createIcon(glyphs.history, 16);
export const ClipboardIcon = createIcon(glyphs.clipboard, 16);
export const PlayIcon = createIcon(glyphs.play, 16);
export const StopIcon = createIcon(glyphs.stop, 16);
export const RetryIcon = createIcon(glyphs.arrowCounterclockwise, 16);
export const RestartIcon = createIcon(glyphs.arrowClockwise, 14);
export const RefreshIcon = createIcon(glyphs.refresh, 14);
export const SignOutIcon = createIcon(glyphs.logOut, 14);
/** A broken ring; spin it with `animate-spin`. */
export const SpinnerIcon = createIcon(glyphs.spinner, 16);
export const MoreVerticalIcon = createIcon(glyphs.moreVertical, 16);
export const MoreHorizontalIcon = createIcon(glyphs.moreHorizontal, 16);
export const ChevronRightIcon = createIcon(glyphs.chevronRight, 14);
export const ChevronUpDownIcon = createIcon(glyphs.chevronUpDown, 14);
export const ExternalLinkIcon = createIcon(glyphs.open, 14);
export const SunIcon = createIcon(glyphs.sun, 12);
export const MoonIcon = createIcon(glyphs.moon, 12);

// ---- Note editor toolbar ----
export const TextFormatIcon = createIcon(glyphs.textFont, 16);
export const BoldIcon = createIcon(glyphs.textBold, 16);
export const ItalicIcon = createIcon(glyphs.textItalic, 16);
export const UnderlineIcon = createIcon(glyphs.textUnderline, 16);
export const StrikethroughIcon = createIcon(glyphs.textStrikethrough, 16);
export const BulletListIcon = createIcon(glyphs.bulletList, 16);
export const NumberListIcon = createIcon(glyphs.numberList, 16);
export const TaskListIcon = createIcon(glyphs.taskList, 16);
export const QuoteIcon = createIcon(glyphs.textQuote, 16);
export const CodeIcon = createIcon(glyphs.code, 16);
export const LinkIcon = createIcon(glyphs.link, 16);
