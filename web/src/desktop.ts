// Typed bridge for the optional Superspace macOS desktop app (desktop/preload.cjs).
// Returns undefined when running in a standard desktop or mobile browser.

export type DesktopCommand =
  | 'settings'
  | 'new-thread'
  | 'command-palette'
  | 'toggle-sidebar'
  | 'toggle-changes'
  | 'toggle-immersive';

export type AppIconMode = 'system' | 'dark' | 'light';

export interface BackdropLuminanceSample {
  luminance: number;
  tone: 'dark' | 'light';
}

export interface SuperspaceDesktopBridge {
  readonly platform: 'macos';
  getLocalPairingKey(): Promise<string | null>;
  getAppIconMode?(): Promise<AppIconMode>;
  setAppIconMode?(mode: AppIconMode): Promise<AppIconMode>;
  captureViewportImage?(): Promise<{ name: string; type: string; data: string } | null>;
  sampleBackdropLuminance?(rect: {
    x: number;
    y: number;
    width: number;
    height: number;
  }): Promise<BackdropLuminanceSample | null>;
  setAttentionCount(count: number): void;
  notify(payload: { waitingCount: number; targetSessionId?: string }): void;
  onFocusTarget(cb: (payload: { sessionId?: string }) => void): () => void;
  onCommand(cb: (cmd: DesktopCommand) => void): () => void;
  getPathForFile(file: File): string;
}

declare global {
  interface Window {
    superspaceDesktop?: SuperspaceDesktopBridge;
  }
}

export function desktopBridge(): SuperspaceDesktopBridge | undefined {
  return typeof window !== 'undefined' ? window.superspaceDesktop : undefined;
}
