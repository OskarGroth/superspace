import { render } from '@solidjs/web';
import { App } from './App.tsx';
import { desktopBridge } from './desktop.ts';
import { registerExtension } from './extensions.ts';
import { renderHtmlExtension } from './SandboxFrame.tsx';
import { adoptPairingLink, key, pair, unpaired } from './state/key.ts';
import { applyTheme } from './theme.ts';
import './styles.css';

for (const name of ['html', 'superspace-ui', 'inline-vis']) registerExtension(name, renderHtmlExtension);
applyTheme();

adoptPairingLink();
unpaired.set(!key());

// In the macOS desktop app connected to localhost, auto-pair over origin-gated private IPC
// without ever putting the permanent secret into URLs or navigation history.
const desktop = desktopBridge();
if (desktop) {
  let resyncing = false;
  const syncLocalKey = () => {
    if (resyncing) return;
    resyncing = true;
    void desktop
      .getLocalPairingKey()
      .then((secret) => {
        if (secret && secret !== key()) pair(secret);
      })
      .catch(() => {})
      .finally(() => {
        resyncing = false;
      });
  };
  if (!key()) syncLocalKey();
  unpaired.subscribe(() => {
    if (unpaired.get()) syncLocalKey();
  });
}

render(() => <App />, document.getElementById('root')!);
