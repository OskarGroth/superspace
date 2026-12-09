// Client-side Zero-Content Web Push subscription manager (iPhone PWA + desktop browsers).

import { post } from '../api.ts';
import { key } from './key.ts';
import { openTriage } from './triage.ts';

export interface PushClientStatus {
  supported: boolean;
  permission: NotificationPermission | 'unsupported';
  subscribed: boolean;
  deviceCount: number;
  iosNeedsHomeScreen: boolean;
}

function urlBase64ToUint8Array(base64String: string): Uint8Array<ArrayBuffer> {
  const padding = '='.repeat((4 - (base64String.length % 4)) % 4);
  const base64 = (base64String + padding).replace(/-/g, '+').replace(/_/g, '/');
  const raw = atob(base64);
  const out = new Uint8Array(new ArrayBuffer(raw.length));
  for (let i = 0; i < raw.length; i++) out[i] = raw.charCodeAt(i);
  return out;
}

function isIosStandaloneNeeded(): boolean {
  if (typeof navigator === 'undefined' || typeof window === 'undefined') return false;
  const ua = navigator.userAgent || '';
  const isIos = /iPhone|iPad|iPod/i.test(ua) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
  if (!isIos) return false;
  const standalone =
    (navigator as unknown as { standalone?: boolean }).standalone === true ||
    window.matchMedia?.('(display-mode: standalone)').matches;
  return !standalone;
}

let swMessageWired = false;
export function initPushListener(): void {
  if (swMessageWired || typeof navigator === 'undefined' || !('serviceWorker' in navigator)) return;
  swMessageWired = true;
  navigator.serviceWorker.addEventListener('message', (ev) => {
    if ((ev.data as { type?: string } | undefined)?.type === 'superspace:open-triage') {
      openTriage();
    }
  });
}

async function ensureServiceWorker(): Promise<ServiceWorkerRegistration | undefined> {
  if (typeof navigator === 'undefined' || !('serviceWorker' in navigator)) return undefined;
  initPushListener();
  try {
    const existing = await navigator.serviceWorker.getRegistration('/sw.js');
    if (existing) return existing;
    return await navigator.serviceWorker.register('/sw.js', { scope: '/' });
  } catch {
    return undefined;
  }
}

export async function getPushStatus(): Promise<PushClientStatus> {
  const iosNeedsHomeScreen = isIosStandaloneNeeded();
  const hasApis =
    typeof window !== 'undefined' &&
    'serviceWorker' in navigator &&
    'PushManager' in window &&
    typeof Notification !== 'undefined';

  if (!hasApis) {
    return {
      supported: false,
      permission: 'unsupported',
      subscribed: false,
      deviceCount: 0,
      iosNeedsHomeScreen,
    };
  }

  initPushListener();
  const k = key();
  let deviceCount = 0;
  let serverHas = false;
  let currentSub: PushSubscription | null = null;
  try {
    const reg = await navigator.serviceWorker.getRegistration('/sw.js');
    currentSub = reg ? await reg.pushManager.getSubscription() : null;
    const q = currentSub ? `?endpoint=${encodeURIComponent(currentSub.endpoint)}` : '';
    const res = await fetch(`/api/push/status${q}`, {
      cache: 'no-store',
      headers: k ? { 'x-superspace-key': k } : undefined,
    });
    if (res.ok) {
      const data = (await res.json()) as { count?: number; subscribed?: boolean };
      deviceCount = data.count ?? 0;
      serverHas = Boolean(data.subscribed);
    }
  } catch {
    // Non-fatal.
  }

  return {
    supported: true,
    permission: Notification.permission,
    subscribed: Boolean(currentSub && serverHas),
    deviceCount,
    iosNeedsHomeScreen,
  };
}

export async function enablePush(): Promise<PushClientStatus> {
  if (typeof Notification === 'undefined' || !('serviceWorker' in navigator) || !('PushManager' in window)) {
    throw new Error(
      isIosStandaloneNeeded()
        ? 'On iPhone, tap Share → Add to Home Screen first to enable Push Notifications.'
        : 'Push notifications are not supported in this browser.',
    );
  }
  const perm = await Notification.requestPermission();
  if (perm !== 'granted') {
    throw new Error('Notification permission was not granted.');
  }
  const reg = await ensureServiceWorker();
  if (!reg) throw new Error('Could not register Superspace service worker.');
  await navigator.serviceWorker.ready;

  const k = key();
  const res = await fetch('/api/push/status', {
    cache: 'no-store',
    headers: k ? { 'x-superspace-key': k } : undefined,
  });
  if (!res.ok) throw new Error('Could not fetch VAPID public key from host.');
  const { publicKey } = (await res.json()) as { publicKey?: string };
  if (!publicKey) throw new Error('Host did not provide a VAPID public key.');

  let sub = await reg.pushManager.getSubscription();
  if (!sub) {
    sub = await reg.pushManager.subscribe({
      userVisibleOnly: true,
      applicationServerKey: urlBase64ToUint8Array(publicKey),
    });
  }
  await post('/api/push/subscribe', { subscription: sub.toJSON() });
  return getPushStatus();
}

export async function disablePush(): Promise<PushClientStatus> {
  if ('serviceWorker' in navigator) {
    const reg = await navigator.serviceWorker.getRegistration('/sw.js');
    const sub = reg ? await reg.pushManager.getSubscription() : null;
    if (sub) {
      await post('/api/push/unsubscribe', { endpoint: sub.endpoint }).catch(() => {});
      await sub.unsubscribe().catch(() => {});
    }
  }
  return getPushStatus();
}

export async function sendTestPush(): Promise<{ sent: number; failed: number }> {
  let endpoint: string | undefined;
  if ('serviceWorker' in navigator) {
    const reg = await navigator.serviceWorker.getRegistration('/sw.js');
    const sub = reg ? await reg.pushManager.getSubscription() : null;
    endpoint = sub?.endpoint;
  }
  return post<{ sent: number; failed: number }>('/api/push/test', endpoint ? { endpoint } : {});
}
