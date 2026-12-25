export type MenuOption<Id extends string = string> = { readonly id: Id; readonly title: string };

export type MenuAction = { title: string; onPress: () => void; destructive?: boolean; disabled?: boolean };

type Shared = {
  /** What VoiceOver calls the menu's button. */
  accessibilityLabel: string;
  disabled?: boolean;
  /** What is drawn as the menu's button. */
  children: React.ReactElement;
};

export type MenuProps<Id extends string = string> = Shared &
  (
    | { options: readonly MenuOption<Id>[]; value: Id; onChange: (id: Id) => void; title?: string }
    | { actions: MenuAction[] }
  );
