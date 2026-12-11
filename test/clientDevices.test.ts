import { describe, expect, it } from 'vitest';
import { ClientDeviceRegistry, type ClientActionDispatchEvent } from '../server/clientDevices.ts';

describe('ClientDeviceRegistry', () => {
  it('sanitizes app lists, expires stale devices, and formats list_client_apps without leaking titles', () => {
    let clock = 1_000_000;
    const reg = new ClientDeviceRegistry({ ttlMs: 30_000, now: () => clock });

    reg.heartbeat({
      deviceId: 'mbp-oskar',
      deviceName: 'Oskar’s MacBook Pro\n',
      platform: 'macos',
      canCaptureWindows: true,
      screenRecordingGranted: true,
      openApps: ['Signal', 'signal', ' Safari\t', 'Linear'],
      installedApps: ['Signal', 'Slack', 'Safari', 'Notes', 'Spotify'],
      activeApp: 'Signal',
    });

    reg.noteSessionDevice('sess-1', 'mbp-oskar');

    const fullText = reg.formatListForAgent('sess-1');
    expect(fullText).toContain('Oskar’s MacBook Pro (deviceId: mbp-oskar, active for this session)');
    expect(fullText).toContain('Currently shown in Space: Signal');
    expect(fullText).toContain('Open apps (3): Linear, Safari, Signal');
    expect(fullText).toContain('Installed apps (5): Notes, Safari, Signal, Slack, Spotify');

    const filtered = reg.formatListForAgent('sess-1', 'sig');
    expect(filtered).toContain('Open apps (1): Signal');
    expect(filtered).toContain('Installed apps (1): Signal');
    expect(filtered).not.toContain('Spotify');

    // Advance past TTL -> device automatically expires
    clock += 35_000;
    expect(reg.listOnline()).toHaveLength(0);
    expect(reg.formatListForAgent('sess-1')).toContain('No connected Superspace client Mac');
  });

  it('routes present_client_app to the session active device and resolves synchronous client action results', async () => {
    let clock = 2_000_000;
    const dispatched: ClientActionDispatchEvent[] = [];
    const reg = new ClientDeviceRegistry({
      ttlMs: 60_000,
      now: () => clock,
      onDispatch: (ev) => dispatched.push(ev),
    });

    reg.heartbeat({
      deviceId: 'studio-local',
      deviceName: 'Mac Studio',
      platform: 'macos',
      canCaptureWindows: true,
      screenRecordingGranted: true,
      openApps: ['Xcode'],
      installedApps: ['Xcode'],
    });
    clock += 1_000;
    reg.heartbeat({
      deviceId: 'mbp-oskar',
      deviceName: 'Oskar’s MacBook Pro',
      platform: 'macos',
      canCaptureWindows: true,
      screenRecordingGranted: true,
      openApps: ['Signal'],
      installedApps: ['Signal', 'Notes'],
    });

    // Session was prompted from mbp-oskar -> routes there even if another Mac heartbeats later
    reg.noteSessionDevice('sess-42', 'mbp-oskar');
    clock += 1_000;
    reg.heartbeat({
      deviceId: 'studio-local',
      deviceName: 'Mac Studio',
      platform: 'macos',
      canCaptureWindows: true,
      screenRecordingGranted: true,
      openApps: ['Xcode'],
      installedApps: ['Xcode'],
    });

    const pending = reg.dispatchPresentApp({
      sessionId: 'sess-42',
      appName: 'Signal',
      focus: false,
      timeoutMs: 2_000,
    });

    expect(dispatched).toHaveLength(1);
    expect(dispatched[0].deviceId).toBe('mbp-oskar');
    expect(dispatched[0].appName).toBe('Signal');
    expect(dispatched[0].action).toBe('present_app');

    const matched = reg.resolveActionResult({
      actionId: dispatched[0].actionId,
      ok: true,
      status: 'presented',
      appName: 'Signal',
    });
    expect(matched).toBe(true);

    const outcome = await pending;
    expect(outcome.ok).toBe(true);
    expect(outcome.status).toBe('presented');
    expect(outcome.message).toContain('Presented Signal live inside the user’s Space on Oskar’s MacBook Pro');
  });

  it('handles not_found, permission_required, offline, and timeout cleanly', async () => {
    const dispatched: ClientActionDispatchEvent[] = [];
    const reg = new ClientDeviceRegistry({
      onDispatch: (ev) => dispatched.push(ev),
    });

    // Offline
    const offline = await reg.dispatchPresentApp({ appName: 'Signal', timeoutMs: 500 });
    expect(offline.ok).toBe(false);
    expect(offline.status).toBe('offline');

    reg.heartbeat({
      deviceId: 'mbp-oskar',
      deviceName: 'Oskar’s MacBook Pro',
      platform: 'macos',
      canCaptureWindows: true,
      screenRecordingGranted: false,
      openApps: [],
      installedApps: ['Signal'],
    });

    // Permission required
    const permPromise = reg.dispatchPresentApp({ appName: 'Signal', timeoutMs: 1_000 });
    reg.resolveActionResult({
      actionId: dispatched[0].actionId,
      ok: true,
      status: 'permission_required',
      appName: 'Signal',
    });
    const permRes = await permPromise;
    expect(permRes.ok).toBe(true);
    expect(permRes.status).toBe('permission_required');

    // Not found
    const nfPromise = reg.dispatchPresentApp({ appName: 'NonExistentApp', timeoutMs: 1_000 });
    reg.resolveActionResult({
      actionId: dispatched[1].actionId,
      ok: false,
      status: 'not_found',
      appName: 'NonExistentApp',
    });
    const nfRes = await nfPromise;
    expect(nfRes.ok).toBe(false);
    expect(nfRes.status).toBe('not_found');
    expect(nfRes.message).toContain('was not found installed');

    // Timeout
    const timeoutRes = await reg.dispatchPresentApp({ appName: 'Signal', timeoutMs: 500 });
    expect(timeoutRes.ok).toBe(false);
    expect(timeoutRes.status).toBe('timeout');
  });
});
