// Top-right floating User icon button & smoked-glass menu (Xbox / spatial HUD inspired).
// Opens a quiet popover giving access to Settings (⌘,) and workspace controls.

import { createEffect, createSignal, onSettled, Show } from 'solid-js';
import { followQuota, refreshQuota } from '../state/quota.ts';
import { IMPORT, select } from '../state/route.ts';
import { FileTextIcon, SettingsIcon, UserIcon } from './icons.tsx';
import { QuotaAlertChip, QuotaPopoverSection } from './QuotaSection.tsx';

export interface UserMenuProps {
  connected: boolean;
  device?: string;
  owner?: string;
  onOpenSettings: () => void;
}

export function UserMenu(props: UserMenuProps) {
  const [open, setOpen] = createSignal(false);
  let wrapEl: HTMLDivElement | undefined;

  onSettled(() => followQuota());

  createEffect(
    () => open(),
    (isOpen) => {
      if (!isOpen) return;
      void refreshQuota();
      const onPointerDown = (e: PointerEvent) => {
        if (wrapEl && e.target instanceof Node && !wrapEl.contains(e.target)) {
          setOpen(false);
        }
      };
      const onKeyDown = (e: KeyboardEvent) => {
        if (e.key === 'Escape') {
          e.stopPropagation();
          setOpen(false);
        }
      };
      window.addEventListener('pointerdown', onPointerDown, true);
      window.addEventListener('keydown', onKeyDown, true);
      return () => {
        window.removeEventListener('pointerdown', onPointerDown, true);
        window.removeEventListener('keydown', onKeyDown, true);
      };
    },
  );

  return (
    <div ref={(el) => (wrapEl = el)} class="user-menu-wrap">
      <span class="user-menu-remote" title={props.connected ? `Connected via ${props.device ?? 'Local'}` : 'Reconnecting to host'}>
        <span class={['wb-conn-dot', { off: !props.connected }]} />
        <span>{props.connected ? (props.device ?? 'Local') : 'Reconnecting…'}</span>
      </span>
      <QuotaAlertChip onClick={() => setOpen((v) => !v)} />
      <button
        type="button"
        class={['user-menu-btn', { open: open() }]}
        title="Account & Settings"
        aria-label="User menu"
        aria-haspopup="menu"
        aria-expanded={open() ? 'true' : 'false'}
        onClick={() => setOpen((v) => !v)}
      >
        <UserIcon size={15} />
      </button>

      <Show when={open()}>
        <div class="user-menu-pop" role="menu" aria-label="User menu">
          <div class="user-menu-head">
            <span class="user-menu-avatar" aria-hidden="true">
              <UserIcon size={14} />
            </span>
            <div class="user-menu-ident">
              <span class="user-menu-name">{props.owner ?? 'Workspace'}</span>
              <span class="user-menu-sub">
                <span class={['wb-conn-dot', { off: !props.connected }]} />
                <span>{props.connected ? (props.device ?? 'Local') : 'Reconnecting…'}</span>
              </span>
            </div>
          </div>

          <div class="user-menu-sep" />

          <QuotaPopoverSection />

          <div class="user-menu-sep" />

          <button
            type="button"
            role="menuitem"
            class="user-menu-item"
            onClick={() => {
              setOpen(false);
              props.onOpenSettings();
            }}
          >
            <SettingsIcon size={14} />
            <span>Settings…</span>
            <kbd class="kbd">⌘,</kbd>
          </button>

          <button
            type="button"
            role="menuitem"
            class="user-menu-item"
            onClick={() => {
              setOpen(false);
              select(IMPORT);
            }}
          >
            <FileTextIcon size={14} />
            <span>Import conversation…</span>
          </button>
        </div>
      </Show>
    </div>
  );
}
