// Whisper-quiet top-bar pill strip for overflow/parked workspace slots (Milestone 13B).
// Renders strictly when `props.parked.length > 0` so narrow viewports stay uncluttered
// while keeping every parked surface one click away from restoring onto the stage.

import { createMemo, For, Show } from 'solid-js';
import type { Artifact, SessionSummary, WorkspaceSlot, WorkspaceSlotKind } from '../../../shared/types.ts';
import { plainTitle } from '../format.ts';
import { artifactTitle } from './ArtifactSurface.tsx';
import { PinIcon, XIcon } from './icons.tsx';
import './workspaceStage.css';

export interface ParkedSlotsBarProps {
  parked: WorkspaceSlot[];
  artifacts: Map<string, Artifact>;
  sessions: Map<string, SessionSummary>;
  onRestore: (slotId: string) => void;
  onDismiss?: (slotId: string) => void;
}

const PARKED_KIND_LABELS: Record<WorkspaceSlotKind, string> = {
  thread: 'Thread',
  artifact: 'Artifact',
  changes: 'Changes',
  terminal: 'Terminal',
  mission: 'Mission',
  widget: 'Widget',
  preview: 'Preview',
};

function resolveSlotSession(
  slot: WorkspaceSlot,
  artifact: Artifact | undefined,
  sessions: Map<string, SessionSummary>,
): SessionSummary | undefined {
  const sid = slot.sessionId ?? artifact?.sessionId;
  return sid ? sessions.get(sid) : undefined;
}

function resolveSlotArtifact(
  slot: WorkspaceSlot,
  artifacts: Map<string, Artifact>,
): Artifact | undefined {
  if (slot.artifactId) {
    const direct = artifacts.get(slot.artifactId);
    if (direct) return direct;
  }
  if (slot.kind === 'thread' && slot.sessionId) {
    return artifacts.get(`thread:${slot.sessionId}`);
  }
  return undefined;
}

/**
 * Resolves a crisp, human-readable label for a parked slot chip:
 * explicit `slot.title` -> artifact title -> session title -> capitalized `slot.kind`.
 */
export function resolveParkedSlotLabel(
  slot: WorkspaceSlot,
  artifacts: Map<string, Artifact>,
  sessions: Map<string, SessionSummary>,
): string {
  const explicit = slot.title?.trim();
  if (explicit) return explicit;

  const art = resolveSlotArtifact(slot, artifacts);
  const sess = resolveSlotSession(slot, art, sessions);

  if (art) {
    return artifactTitle(art, sess);
  }

  if (sess) {
    if (slot.kind === 'changes') return `Changes · ${sess.project.name}`;
    if (slot.kind === 'terminal') return `Terminal · ${sess.project.name}`;
    const cleaned = plainTitle(sess.title);
    if (cleaned) return cleaned;
  }

  return PARKED_KIND_LABELS[slot.kind] ?? `${slot.kind.charAt(0).toUpperCase()}${slot.kind.slice(1)}`;
}

export function ParkedSlotsBar(props: ParkedSlotsBarProps) {
  return (
    <Show when={props.parked.length > 0}>
      <div class="parked-bar" role="group" aria-label="Parked workspace surfaces">
        <For each={props.parked} keyed={(s) => s.id}>
          {(slot) => {
            const label = createMemo(() =>
              resolveParkedSlotLabel(slot(), props.artifacts, props.sessions),
            );
            const isPinned = createMemo(() => slot().pinned === true);

            return (
              <div
                class={['parked-chip', { 'is-pinned': isPinned() }]}
                data-slot-id={slot().id}
              >
                <button
                  type="button"
                  class="parked-chip-restore"
                  title={`Restore ${label()} to stage`}
                  aria-label={`Restore ${label()} to stage`}
                  onClick={() => props.onRestore(slot().id)}
                >
                  <Show when={isPinned()}>
                    <span class="parked-chip-pin" aria-hidden="true">
                      <PinIcon size={10} />
                    </span>
                  </Show>
                  <span class="parked-chip-label">{label()}</span>
                </button>

                <Show when={props.onDismiss}>
                  <button
                    type="button"
                    class="parked-chip-dismiss"
                    title={`Close ${label()}`}
                    aria-label={`Close ${label()}`}
                    onClick={() => props.onDismiss?.(slot().id)}
                  >
                    <XIcon size={11} />
                  </button>
                </Show>
              </div>
            );
          }}
        </For>
      </div>
    </Show>
  );
}
