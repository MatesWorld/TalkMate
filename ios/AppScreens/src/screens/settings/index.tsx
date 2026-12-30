// The Settings tab: its overview and every page and sheet that opens from it.
import { page, sheet } from '../../nav';
import type { Routes } from '../../nav';
import { surface } from '../../ui';
import { About, Notice, Notices } from './About';
import { APIKeys, CostAndPrivacy } from './api';
import { Cleanup } from './Cleanup';
import { Computer, ComputerModels } from './computer';
import { DeviceDetails, Devices } from './devices';
import { Dictation } from './Dictation';
import { Keyboard } from './Keyboard';
import { CleanupModelPicker, SpeechModelPicker } from './ModelPicker';
import { Overview } from './Overview';
import type { SettingsRoutes } from './routes';
import { FinishSetup, KeyboardSetup } from './Setup';
import { Usage } from './usage';

const routes: Routes<SettingsRoutes> = {
  // The overview draws its own title, in line with its cards.
  overview: page(Overview, { header: false }),
  setup: page(FinishSetup, { title: 'Finish setup' }),
  dictation: page(Dictation, { title: 'Dictation' }),
  cleanup: page(Cleanup, { title: 'AI Text Cleanup' }),
  keyboard: page(Keyboard, { title: 'Keyboard' }),
  keyboardSetup: page(KeyboardSetup, { title: 'Set up keyboard' }),
  speechModel: sheet(SpeechModelPicker, { title: 'Speech model' }),
  cleanupModel: sheet(CleanupModelPicker, { title: 'Cleanup model' }),
  about: page(About, { title: 'About' }),
  notices: page(Notices, { title: 'Acknowledgements' }),
  notice: page<SettingsRoutes['notice']>(Notice, { title: ({ name }) => name }),

  apiKeys: page(APIKeys, { title: 'API keys' }),
  cost: page(CostAndPrivacy, { title: 'Cost and privacy' }),
  devices: page(Devices, { title: 'Devices' }),
  device: page<SettingsRoutes['device']>(DeviceDetails, { title: (params) => params?.name ?? 'Device' }),
  computer: page(Computer, { title: 'Computer' }),
  models: page(ComputerModels, { title: 'Models' }),
  usage: page(Usage, { title: 'Usage' }),
};

export const Settings = surface('settings', routes, 'overview');
