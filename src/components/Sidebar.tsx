import { Menu, MenuItem, MenuPanel, MenuTrigger } from "./ui/Menu";
import React, { useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import { openUrl } from "@tauri-apps/plugin-opener";
import { toast } from "@ui-sdk/react/toast";
import TalkMateLogo, { BrandMark } from "./icons/TalkMateLogo";
import {
  BoltIcon,
  BookIcon,
  GearshapeIcon,
  HouseIcon,
  UsageIcon,
  type IconComponent,
  LifePreserverIcon,
  NotesIcon,
} from "./icons/sf";
import { HomeScreen } from "./home/HomeScreen";
import { NotesScreen } from "./notes/NotesScreen";
import {
  PersonalVocabularySettings,
  VoiceShortcutsSettings,
  type SettingsCategory,
} from "./settings";
import { NavItem } from "./ui/NavItem";
import { openWhatsNew, useHasTour } from "./whats-new";
const SUPPORT_EMAIL = "support@gettalkmate.com";

export type SidebarSection = keyof typeof SECTIONS_CONFIG;

interface SectionConfig {
  labelKey: string;
  icon: IconComponent;
  component: React.ComponentType;
}

export const SECTIONS_CONFIG = {
  home: {
    labelKey: "sidebar.home",
    icon: HouseIcon,
    component: HomeScreen,
  },
  notes: {
    labelKey: "sidebar.notes",
    icon: NotesIcon,
    component: NotesScreen,
  },
  vocabulary: {
    labelKey: "sidebar.personalVocabulary",
    icon: BookIcon,
    component: PersonalVocabularySettings,
  },
  shortcuts: {
    labelKey: "sidebar.voiceShortcuts",
    icon: BoltIcon,
    component: VoiceShortcutsSettings,
  },
} as const satisfies Record<string, SectionConfig>;

interface SidebarProps {
  activeSection: SidebarSection;
  onSectionChange: (section: SidebarSection) => void;
  /** Settings is a modal, not a section; it stays highlighted while open. */
  settingsOpen: boolean;
  onOpenSettings: (category: SettingsCategory) => void;
  /** Usage is a modal too, highlighted while open. */
  usageOpen: boolean;
  onOpenUsage: () => void;
  /** Re-runs the onboarding wizard (Help → Setup Assistant, as native). */
  onOpenSetupAssistant: () => void;
}

export const Sidebar: React.FC<SidebarProps> = ({
  activeSection,
  onSectionChange,
  settingsOpen,
  onOpenSettings,
  usageOpen,
  onOpenUsage,
  onOpenSetupAssistant,
}) => {
  const { t } = useTranslation();
  const modalOpen = settingsOpen || usageOpen;
  const sections = Object.entries(SECTIONS_CONFIG).map(([id, config]) => ({
    id: id as SidebarSection,
    ...config,
  }));

  return (
    <div className="flex flex-col w-[266px] max-[1099px]:w-[60px] shrink-0 h-full ps-[18px] pe-3.5 max-[1099px]:px-3 pb-4">
      {/* 6pt above the wordmark, below the 32pt title-bar strip, as native. */}
      <div className="flex items-center px-2 pt-1.5 pb-[22px] max-[1099px]:justify-center max-[1099px]:px-0">
        <span className="max-[1099px]:hidden">
          <TalkMateLogo size={22} />
        </span>
        <span className="hidden max-[1099px]:block">
          <BrandMark size={24} />
        </span>
      </div>
      <div className="flex flex-col gap-0.5">
        {sections.map((section) => (
          <NavItem
            key={section.id}
            label={t(section.labelKey)}
            icon={section.icon}
            height={34}
            rail
            isActive={!modalOpen && activeSection === section.id}
            onClick={() => onSectionChange(section.id)}
          />
        ))}
      </div>
      <div className="flex-1" />
      {/* Settings, Help and Usage as one row of icons. In the narrow rail
          they stack. The row sits 3px in, to line up with the items above. */}
      <div className="flex items-center gap-0.5 ms-[3px] max-[1099px]:ms-0 max-[1099px]:flex-col">
        <FooterButton
          label={t("sidebar.settings")}
          icon={GearshapeIcon}
          active={settingsOpen}
          onClick={() => onOpenSettings("general")}
        />
        <HelpMenu onOpenSetupAssistant={onOpenSetupAssistant} />
        <FooterButton
          label={t("usage.title")}
          icon={UsageIcon}
          active={usageOpen}
          onClick={onOpenUsage}
        />
      </div>
    </div>
  );
};

/** A 34px icon tile in the sidebar's footer row. */
const footerButtonClass = (active: boolean) =>
  `flex size-[34px] shrink-0 cursor-pointer items-center justify-center rounded-md transition-[background-color,color,scale] duration-100 active:scale-[0.97] ${
    active
      ? "bg-nav-selection text-nav-selection-text"
      : "text-text-muted hover:bg-overlay-hover"
  }`;

const FooterButton: React.FC<{
  label: string;
  icon: IconComponent;
  active: boolean;
  onClick: () => void;
}> = ({ label, icon: Icon, active, onClick }) => (
  <button
    type="button"
    className={footerButtonClass(active)}
    onClick={onClick}
    data-tip={label}
    data-tip-side="rail"
    aria-label={label}
    aria-current={active ? "page" : undefined}
  >
    <Icon size={20} filled={active} />
  </button>
);

/** Whether the window is narrow enough for the sidebar rail. */
function useRail() {
  const query = "(max-width: 1099px)";
  const [rail, setRail] = useState(() => window.matchMedia(query).matches);
  useEffect(() => {
    const media = window.matchMedia(query);
    const update = () => setRail(media.matches);
    media.addEventListener("change", update);
    return () => media.removeEventListener("change", update);
  }, []);
  return rail;
}

// Help is a small menu, as in the native sidebar, not a screen. It opens
// above its icon, or beside it in the narrow rail.
const HelpMenu: React.FC<{ onOpenSetupAssistant: () => void }> = ({
  onOpenSetupAssistant,
}) => {
  const { t } = useTranslation();
  const rail = useRail();
  // What's new opens the latest tour from its first card, even once seen.
  const hasTour = useHasTour();

  const emailSupport = () => {
    openUrl(`mailto:${SUPPORT_EMAIL}`);
    toast(t("sidebar.supportEmailToast", { email: SUPPORT_EMAIL }));
  };

  return (
    <>
      <Menu>
        <MenuTrigger
          data-tip={t("sidebar.help")}
          data-tip-side="rail"
          aria-label={t("sidebar.help")}
          className={(state) => footerButtonClass(state.open)}
        >
          {(state) => <LifePreserverIcon size={20} filled={state.open} />}
        </MenuTrigger>
        <MenuPanel
          label={t("sidebar.help")}
          placement={rail ? "side" : "above"}
          width={196}
        >
          {hasTour && (
            <MenuItem onSelect={openWhatsNew}>{t("whatsNew.menu")}</MenuItem>
          )}
          <MenuItem onSelect={onOpenSetupAssistant}>
            {t("sidebar.setupAssistant")}
          </MenuItem>
          <MenuItem onSelect={emailSupport}>
            {t("sidebar.supportEmail")}
          </MenuItem>
        </MenuPanel>
      </Menu>
    </>
  );
};
