// Packages desktop/ into a standalone clickable macOS Superspace.app bundle directly from the
// installed Electron.app runtime using APFS clone + PlistBuddy + ad-hoc codesign (zero extra deps).

import { execFileSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = dirname(fileURLToPath(import.meta.url));
const ELECTRON_APP = join(__dirname, 'node_modules', 'electron', 'dist', 'Electron.app');
const OUT_DIR = join(__dirname, 'dist');
const TARGET_APP = join(OUT_DIR, 'Superspace.app');
const ICON_PATH = join(__dirname, 'assets', 'icon.icns');
const ASSETS_CAR_PATH = join(__dirname, 'assets', 'Assets.car');

if (!existsSync(ELECTRON_APP)) {
  throw new Error('Missing Electron.app — run `node desktop/node_modules/electron/install.js` first.');
}
if (!existsSync(ICON_PATH)) {
  throw new Error('Missing desktop/assets/icon.icns — run `npm --prefix desktop run icons` first.');
}

const pkg = JSON.parse(readFileSync(join(__dirname, 'package.json'), 'utf8'));

mkdirSync(OUT_DIR, { recursive: true });
rmSync(TARGET_APP, { recursive: true, force: true });

// Preserve symlinks & resource forks cleanly via ditto.
execFileSync('ditto', [ELECTRON_APP, TARGET_APP], { stdio: 'inherit' });

const contentsDir = join(TARGET_APP, 'Contents');
const resourcesDir = join(contentsDir, 'Resources');
const appDir = join(resourcesDir, 'app');
const plistPath = join(contentsDir, 'Info.plist');

// Replace default Electron placeholder app & icon (+ Liquid Glass Assets.car when compiled).
rmSync(join(resourcesDir, 'default_app.asar'), { force: true });
rmSync(join(resourcesDir, 'electron.icns'), { force: true });
copyFileSync(ICON_PATH, join(resourcesDir, 'Superspace.icns'));
if (existsSync(ASSETS_CAR_PATH)) {
  copyFileSync(ASSETS_CAR_PATH, join(resourcesDir, 'Assets.car'));
}

// Copy only runtime desktop app files into Resources/app/.
mkdirSync(join(appDir, 'assets'), { recursive: true });
writeFileSync(
  join(appDir, 'package.json'),
  JSON.stringify(
    {
      name: 'superspace',
      version: pkg.version,
      type: 'module',
      main: 'main.mjs',
    },
    null,
    2,
  ) + '\n',
);
for (const file of ['main.mjs', 'preload.cjs', 'offline.html']) {
  copyFileSync(join(__dirname, file), join(appDir, file));
}
for (const icon of ['trayTemplate.png', 'trayTemplate@2x.png', 'dock-icon-dark.png', 'dock-icon-light.png']) {
  const src = join(__dirname, 'assets', icon);
  if (existsSync(src)) copyFileSync(src, join(appDir, 'assets', icon));
}

// Rename executable so Activity Monitor & macOS menu bar show "Superspace".
renameSync(join(contentsDir, 'MacOS', 'Electron'), join(contentsDir, 'MacOS', 'Superspace'));

// Configure Info.plist cleanly via PlistBuddy.
const plistSet = (key, value, type = 'string') => {
  try {
    execFileSync('/usr/libexec/PlistBuddy', ['-c', `Set :${key} ${value}`, plistPath], { stdio: 'ignore' });
  } catch {
    execFileSync('/usr/libexec/PlistBuddy', ['-c', `Add :${key} ${type} ${value}`, plistPath], { stdio: 'ignore' });
  }
};

plistSet('CFBundleName', 'Superspace');
plistSet('CFBundleDisplayName', 'Superspace');
plistSet('CFBundleExecutable', 'Superspace');
plistSet('CFBundleIdentifier', 'dev.superspace.desktop');
plistSet('CFBundleIconFile', 'Superspace.icns');
if (existsSync(ASSETS_CAR_PATH)) {
  plistSet('CFBundleIconName', 'Superspace');
}
plistSet('CFBundleShortVersionString', pkg.version);
plistSet('CFBundleVersion', pkg.version);
plistSet('LSApplicationCategoryType', 'public.app-category.developer-tools');
plistSet('LSMinimumSystemVersion', '13.0');
plistSet(
  'NSMicrophoneUsageDescription',
  'Superspace uses your microphone strictly for 100% local Metal Whisper voice dictation on your Mac.',
);

// Ad-hoc sign the bundle so macOS LaunchServices, Dock, and TCC permissions work cleanly.
execFileSync('codesign', ['--force', '--deep', '--sign', '-', TARGET_APP], { stdio: 'inherit' });

// Also emit a compact macOS zip archive for one-command Tailscale sync to secondary Macs.
const ZIP_PATH = join(OUT_DIR, 'Superspace-macOS.zip');
rmSync(ZIP_PATH, { force: true });
execFileSync('ditto', ['-c', '-k', '--sequesterRsrc', '--keepParent', TARGET_APP, ZIP_PATH], { stdio: 'inherit' });

// Mirror archive & generated icons into Superspace's state dir so the background LaunchAgent release worktree can serve them directly.
const stateDesktopDir = join(
  process.env.SUPERSPACE_STATE_DIR?.trim() || join(homedir(), 'Library', 'Application Support', 'Superspace'),
  'desktop',
);
mkdirSync(stateDesktopDir, { recursive: true, mode: 0o700 });
copyFileSync(ZIP_PATH, join(stateDesktopDir, 'Superspace-macOS.zip'));
copyFileSync(ICON_PATH, join(stateDesktopDir, 'icon.icns'));
if (existsSync(ASSETS_CAR_PATH)) {
  copyFileSync(ASSETS_CAR_PATH, join(stateDesktopDir, 'Assets.car'));
}
for (const icon of ['trayTemplate.png', 'trayTemplate@2x.png', 'dock-icon-dark.png', 'dock-icon-light.png']) {
  const src = join(__dirname, 'assets', icon);
  if (existsSync(src)) copyFileSync(src, join(stateDesktopDir, icon));
}

console.log(`Built macOS app bundle: ${TARGET_APP}`);
console.log(`Built macOS archive:    ${ZIP_PATH}`);
