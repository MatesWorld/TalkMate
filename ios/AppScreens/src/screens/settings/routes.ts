// Every page and sheet of the Settings tab, by the name it is opened with. A name is also a
// part of the path the app opens at launch (`-openScreen settings/computer/models`), so each
// is one word without a slash.
//
// The pages of `api`, `devices`, `computer` and `usage` are in the folders of those
// names; each folder's `index.tsx` exports the components named in `index.tsx` here.
export type SettingsRoutes = {
  overview: undefined;
  /** Finish setup: what TalkMate still needs. */
  setup: undefined;
  dictation: undefined;
  cleanup: undefined;
  keyboard: undefined;
  /** How to add the keyboard and allow Full Access (`KeyboardSetupView`, which Home opens as a sheet). */
  keyboardSetup: undefined;
  /** The model picker, as a sheet: one route for each job, so the app can open either by name. */
  speechModel: undefined;
  cleanupModel: undefined;
  about: undefined;
  /** Acknowledgements. */
  notices: undefined;
  /** One notice's text, by its file name. */
  notice: { name: string };

  // ./api
  apiKeys: undefined;
  /** API keys › Cost and privacy. */
  cost: undefined;
  // ./devices
  devices: undefined;
  device: { id: string; name: string };
  // ./computer
  computer: undefined;
  /** Computer › Models: the computer's own models. */
  models: undefined;
  // ./usage
  usage: undefined;
};
