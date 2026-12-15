// Calm, mobile-first Embodied Desktop remote supervision bar and approval crop preview
// for web & iPhone over Tailscale (Solid 2).
//
// Invariants:
// - Never auto-streams video or pixels: "Peek Live" is strictly an explicit manual opt-in tap.
// - 1-tap Stop immediately calls POST /api/desktop/emergency-stop to revoke all grants,
//   release all pointer leases, emit release_all, and clear ephemeral approval crops.
// - Revokes all created object URLs on cleanup so zero ephemeral frames leak in memory.

import { createEffect, createMemo, createSignal, onSettled, Show } from 'solid-js';
import type { DesktopGrantRecord, PendingRequest } from '../../shared/types.ts';
import {
  fetchApprovalCropBlob,
  fetchDesktopPeekBlob,
  fetchDesktopStatus,
  formatGrantRemaining,
  formatPostureLabel,
  isDesktopApprovalRequest,
  triggerDesktopEmergencyStop,
} from './state/desktopSupervision.ts';
import './desktopSupervision.css';

/**
 * Displays an ephemeral cropped target preview inside a pending approval card when the host
 * holds an in-memory crop for `props.requestId`. Renders nothing if no crop is available (404).
 */
export function DesktopApprovalCrop(props: { requestId: string; enabled?: boolean }) {
  const [cropUrl, setCropUrl] = createSignal<string>();

  createEffect(
    () => (props.enabled === false ? '' : props.requestId),
    (requestId) => {
      if (!requestId) {
        setCropUrl((prev) => {
          if (prev) URL.revokeObjectURL(prev);
          return undefined;
        });
        return;
      }
      const ac = new AbortController();
      let activeUrl: string | undefined;
      void fetchApprovalCropBlob(requestId, ac.signal)
        .then((blob) => {
          if (ac.signal.aborted || !blob) return;
          activeUrl = URL.createObjectURL(blob);
          setCropUrl((prev) => {
            if (prev) URL.revokeObjectURL(prev);
            return activeUrl;
          });
        })
        .catch(() => {});
      return () => {
        ac.abort();
        if (activeUrl) {
          URL.revokeObjectURL(activeUrl);
        }
        setCropUrl((prev) => {
          if (prev && prev !== activeUrl) URL.revokeObjectURL(prev);
          return undefined;
        });
      };
    },
  );

  return (
    <Show when={cropUrl()}>
      {(url) => (
        <div class="desktop-crop-block">
          <div class="desktop-viewport-frame">
            <img class="desktop-crop-image" src={url()} alt="Target preview for desktop approval" />
            <div class="desktop-crop-caption">
              <span>Target preview</span>
              <span>Ephemeral</span>
            </div>
          </div>
        </div>
      )}
    </Show>
  );
}

/**
 * Calm supervision strip pinned above the composer whenever this session has an active desktop
 * grant or a pending desktop approval. Provides an explicit opt-in "Peek Live" snapshot toggle
 * and a 1-tap Stop button.
 */
export function DesktopSupervisionBar(props: {
  sessionId: string;
  pending?: PendingRequest[];
  snapshotSeq?: number;
}) {
  const [grants, setGrants] = createSignal<DesktopGrantRecord[]>([]);
  const [peekOpen, setPeekOpen] = createSignal(false);
  const [peekBusy, setPeekBusy] = createSignal(false);
  const [peekUrl, setPeekUrl] = createSignal<string>();
  const [peekFrameId, setPeekFrameId] = createSignal<string>();
  const [stopBusy, setStopBusy] = createSignal(false);
  const [error, setError] = createSignal<string>();

  const pendingDesktopRequests = createMemo(() =>
    (props.pending ?? []).filter((req) => isDesktopApprovalRequest(req)),
  );
  const primaryGrant = createMemo<DesktopGrantRecord | undefined>(() => grants()[0]);
  const primaryApproval = createMemo<PendingRequest | undefined>(() => pendingDesktopRequests()[0]);
  const visible = createMemo(() => Boolean(primaryGrant() || primaryApproval()));

  const clearPeekImage = () => {
    setPeekUrl((prev) => {
      if (prev) URL.revokeObjectURL(prev);
      return undefined;
    });
    setPeekFrameId(undefined);
  };

  let disposed = false;
  let peekReqGen = 0;

  onSettled(() => () => {
    disposed = true;
    peekReqGen += 1;
    clearPeekImage();
  });

  // Hydrate active desktop grants on session change, SSE reconnect, or pending approval changes.
  createEffect(
    () => ({
      sid: props.sessionId,
      seq: props.snapshotSeq ?? 0,
      pendingCount: pendingDesktopRequests().length,
    }),
    ({ sid }) => {
      if (!sid) {
        peekReqGen += 1;
        setGrants([]);
        setPeekOpen(false);
        setPeekBusy(false);
        clearPeekImage();
        return;
      }
      const ac = new AbortController();
      void fetchDesktopStatus(sid, ac.signal)
        .then((status) => {
          if (disposed || ac.signal.aborted) return;
          setGrants(status?.grants ?? []);
          if (!status?.grants?.length) {
            peekReqGen += 1;
            setPeekOpen(false);
            setPeekBusy(false);
            clearPeekImage();
          }
        })
        .catch(() => {});
      return () => ac.abort();
    },
  );

  // Also refresh periodically only while a grant is actively held so expiry updates cleanly.
  createEffect(
    () => (grants().length > 0 ? props.sessionId : ''),
    (sid) => {
      if (!sid) return;
      const timer = setInterval(() => {
        void fetchDesktopStatus(sid)
          .then((status) => {
            if (disposed) return;
            setGrants(status?.grants ?? []);
            if (!status?.grants?.length) {
              peekReqGen += 1;
              setPeekOpen(false);
              setPeekBusy(false);
              clearPeekImage();
            }
          })
          .catch(() => {});
      }, 15_000);
      return () => clearInterval(timer);
    },
  );

  const loadPeekSnapshot = async (grantId: string) => {
    if (peekBusy() || disposed) return;
    const gen = ++peekReqGen;
    setPeekBusy(true);
    setError(undefined);
    try {
      const { blob, frameId } = await fetchDesktopPeekBlob(grantId);
      if (disposed || gen !== peekReqGen) return;
      const nextUrl = URL.createObjectURL(blob);
      setPeekUrl((prev) => {
        if (prev) URL.revokeObjectURL(prev);
        return nextUrl;
      });
      setPeekFrameId(frameId);
    } catch (err) {
      if (disposed || gen !== peekReqGen) return;
      setError((err as Error).message || 'Could not capture desktop peek snapshot.');
    } finally {
      if (!disposed && gen === peekReqGen) {
        setPeekBusy(false);
      }
    }
  };

  const togglePeek = () => {
    const grant = primaryGrant();
    if (!grant) return;
    if (peekOpen()) {
      peekReqGen += 1;
      setPeekOpen(false);
      setPeekBusy(false);
      clearPeekImage();
      setError(undefined);
      return;
    }
    setPeekOpen(true);
    void loadPeekSnapshot(grant.id);
  };

  const emergencyStop = async () => {
    if (stopBusy()) return;
    peekReqGen += 1;
    setStopBusy(true);
    setPeekOpen(false);
    setPeekBusy(false);
    clearPeekImage();
    setError(undefined);
    try {
      await triggerDesktopEmergencyStop();
      if (disposed) return;
      setGrants([]);
    } catch (err) {
      if (disposed) return;
      setError((err as Error).message || 'Emergency stop failed.');
    } finally {
      if (!disposed) {
        setStopBusy(false);
      }
    }
  };

  const statusHeadline = createMemo(() => {
    const grant = primaryGrant();
    if (grant) {
      return `Helping in ${grant.appName}`;
    }
    return 'Desktop approval waiting';
  });

  const statusDetail = createMemo(() => {
    const grant = primaryGrant();
    if (!grant) return undefined;
    const parts = [formatPostureLabel(grant.posture), formatGrantRemaining(grant.expiresAt)];
    if (grants().length > 1) parts.push(`+${grants().length - 1} more`);
    return parts.join(' · ');
  });

  return (
    <Show when={visible()}>
      <div class="desktop-supervision-bar" role="region" aria-label="Desktop supervision">
        <div class="desktop-supervision-row">
          <div class="desktop-supervision-status">
            <span class="desktop-supervision-dot" aria-hidden="true" />
            <span class="desktop-supervision-title">{statusHeadline()}</span>
            <Show when={statusDetail()}>
              {(detail) => <span class="desktop-supervision-meta">{detail()}</span>}
            </Show>
          </div>
          <div class="desktop-supervision-actions">
            <Show when={primaryGrant()}>
              {(grant) => (
                <>
                  <button
                    type="button"
                    class={['desktop-supervision-btn', { active: peekOpen() }]}
                    aria-pressed={peekOpen() ? 'true' : 'false'}
                    disabled={peekBusy()}
                    onClick={togglePeek}
                  >
                    {peekOpen() ? 'Hide peek' : 'Peek Live'}
                  </button>
                  <Show when={peekOpen()}>
                    <button
                      type="button"
                      class="desktop-supervision-btn"
                      disabled={peekBusy()}
                      onClick={() => void loadPeekSnapshot(grant().id)}
                    >
                      {peekBusy() ? 'Refreshing…' : 'Refresh'}
                    </button>
                  </Show>
                </>
              )}
            </Show>
            <button
              type="button"
              class="desktop-supervision-btn danger"
              disabled={stopBusy()}
              onClick={() => void emergencyStop()}
            >
              {stopBusy() ? 'Stopping…' : 'Stop'}
            </button>
          </div>
        </div>

        <Show when={peekOpen() && peekUrl()}>
          {(url) => (
            <div class="desktop-viewport-frame">
              <img class="desktop-peek-image" src={url()} alt="Manual Peek Live desktop snapshot" />
              <div class="desktop-crop-caption">
                <span>Peek Live snapshot</span>
                <span>{peekFrameId() ? `Frame ${peekFrameId()}` : 'Ephemeral'}</span>
              </div>
            </div>
          )}
        </Show>

        <Show when={error()}>
          {(msg) => (
            <div class="desktop-supervision-error" role="alert">
              {msg()}
            </div>
          )}
        </Show>
      </div>
    </Show>
  );
}
