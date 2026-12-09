// Strictly local-only voice-to-text composer button using Mac Studio Metal Whisper (`POST /api/transcribe`).
// Privacy & lifecycle invariants:
// - Never falls back to cloud browser SpeechRecognition (audio never leaves Oskar's machines).
// - Synchronous acquisition guard prevents overlapping streams on rapid taps.
// - Checks disposal/cancellation immediately after `getUserMedia` resolves so microphone tracks
//   always stop cleanly even if unmounted while permission prompt is open.

import { createSignal, Match, onSettled, Show, Switch } from 'solid-js';
import { key, unpaired } from './state/key.ts';

export interface TranscribeStatusClient {
  available: boolean;
  engine: 'whisper-cli' | 'none';
  model?: string;
  reason?: string;
}

type VoicePhase = 'idle' | 'recording' | 'transcribing';

let statusPromise: Promise<TranscribeStatusClient> | undefined;

export function fetchTranscribeStatus(force = false): Promise<TranscribeStatusClient> {
  if (!force && statusPromise) return statusPromise;
  const k = key();
  statusPromise = fetch('/api/transcribe/status', {
    cache: 'no-store',
    headers: k ? { 'x-superspace-key': k } : undefined,
  })
    .then(async (r) => {
      if (!r.ok) return { available: false, engine: 'none' as const };
      return (await r.json()) as TranscribeStatusClient;
    })
    .catch(() => ({ available: false, engine: 'none' as const }));
  return statusPromise;
}

function pickRecorderMime(): string | undefined {
  if (typeof MediaRecorder === 'undefined' || typeof MediaRecorder.isTypeSupported !== 'function') return undefined;
  const candidates = ['audio/webm;codecs=opus', 'audio/webm', 'audio/mp4', 'audio/ogg;codecs=opus'];
  for (const m of candidates) {
    if (MediaRecorder.isTypeSupported(m)) return m;
  }
  return undefined;
}

function formatSec(sec: number): string {
  const m = Math.floor(sec / 60);
  const s = sec % 60;
  return `${m}:${String(s).padStart(2, '0')}`;
}

function stopMediaTracks(media: MediaStream | undefined): void {
  if (!media) return;
  for (const track of media.getTracks()) {
    try {
      track.stop();
    } catch {
      // Ignore track stop errors.
    }
  }
}

function MicGlyph() {
  return (
    <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
      <rect x="9" y="2" width="6" height="11" rx="3" />
      <path d="M5 10v1a7 7 0 0 0 14 0v-1" />
      <line x1="12" y1="18" x2="12" y2="22" />
      <line x1="8" y1="22" x2="16" y2="22" />
    </svg>
  );
}

export function VoiceButton(props: {
  hint?: string;
  disabled?: boolean;
  onTranscript: (text: string) => void;
  onError?: (msg: string | undefined) => void;
}) {
  const [phase, setPhase] = createSignal<VoicePhase>('idle');
  const [elapsedSec, setElapsedSec] = createSignal(0);
  const [status, setStatus] = createSignal<TranscribeStatusClient | undefined>(undefined);

  let stream: MediaStream | undefined;
  let recorder: MediaRecorder | undefined;
  let chunks: Blob[] = [];
  let timer: ReturnType<typeof setInterval> | undefined;
  let abortCtrl: AbortController | undefined;
  let cancelled = false;
  let disposed = false;
  let acquiring = false;

  const canRecord = () =>
    typeof navigator !== 'undefined' &&
    Boolean(navigator.mediaDevices?.getUserMedia) &&
    typeof MediaRecorder !== 'undefined';

  const stopTimer = () => {
    if (timer !== undefined) {
      clearInterval(timer);
      timer = undefined;
    }
  };

  const releaseMedia = () => {
    stopTimer();
    stopMediaTracks(stream);
    stream = undefined;
    recorder = undefined;
  };

  const cancelAll = () => {
    cancelled = true;
    abortCtrl?.abort();
    abortCtrl = undefined;
    if (recorder && recorder.state !== 'inactive') {
      try {
        recorder.stop();
      } catch {
        // Ignore recorder stop errors.
      }
    }
    releaseMedia();
    chunks = [];
    setElapsedSec(0);
    setPhase('idle');
  };

  onSettled(() => {
    disposed = false;
    void fetchTranscribeStatus().then((s) => {
      if (!disposed) setStatus(s);
    });
    return () => {
      disposed = true;
      cancelAll();
    };
  });

  const uploadAudio = async (blob: Blob, mime: string) => {
    if (disposed || cancelled || blob.size === 0) {
      setPhase('idle');
      return;
    }
    setPhase('transcribing');
    const ac = new AbortController();
    abortCtrl = ac;
    try {
      const headers: Record<string, string> = { 'content-type': mime || 'audio/webm' };
      const k = key();
      if (k) headers['x-superspace-key'] = k;
      if (props.hint) {
        let cleanHint = '';
        for (let i = 0; i < props.hint.length && cleanHint.length < 140; i++) {
          const ch = props.hint.charCodeAt(i);
          cleanHint += ch <= 0x1f || ch === 0x7f ? ' ' : props.hint[i]!;
        }
        cleanHint = cleanHint.trim();
        if (cleanHint) headers['x-superspace-hint'] = cleanHint;
      }
      const res = await fetch('/api/transcribe', {
        method: 'POST',
        headers,
        body: blob,
        signal: ac.signal,
      });
      if (res.status === 401) unpaired.set(true);
      const data = (await res.json().catch(() => ({}))) as { text?: string; error?: string };
      if (ac.signal.aborted || cancelled || disposed) return;
      if (!res.ok) {
        props.onError?.(data.error ?? `Voice transcription failed (${res.status})`);
        return;
      }
      const text = (data.text ?? '').trim();
      if (text) {
        props.onError?.(undefined);
        props.onTranscript(text);
      } else {
        props.onError?.('No speech detected');
      }
    } catch (err) {
      if (ac.signal.aborted || cancelled || disposed) return;
      props.onError?.(err instanceof Error ? err.message : 'Voice transcription failed');
    } finally {
      if (abortCtrl === ac) abortCtrl = undefined;
      if (!disposed) setPhase('idle');
    }
  };

  const stopRecording = () => {
    if (recorder && recorder.state !== 'inactive') {
      try {
        recorder.stop();
      } catch {
        releaseMedia();
        setPhase('idle');
      }
    }
  };

  const startLocalWhisper = async () => {
    if (acquiring || disposed || phase() !== 'idle') return;
    acquiring = true;
    cancelled = false;
    chunks = [];
    props.onError?.(undefined);
    let media: MediaStream | undefined;
    try {
      media = await navigator.mediaDevices.getUserMedia({
        audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true },
      });
    } catch {
      acquiring = false;
      if (!disposed) {
        props.onError?.('Microphone permission denied — allow mic access in browser settings.');
      }
      return;
    }
    acquiring = false;
    // If the user navigated away or cancelled while the permission dialog was open, stop tracks immediately.
    if (disposed || cancelled) {
      stopMediaTracks(media);
      return;
    }
    stream = media;
    const preferredMime = pickRecorderMime();
    try {
      const rec = preferredMime ? new MediaRecorder(media, { mimeType: preferredMime }) : new MediaRecorder(media);
      recorder = rec;
      const effectiveMime = rec.mimeType || preferredMime || 'audio/webm';
      rec.ondataavailable = (ev) => {
        if (ev.data && ev.data.size > 0) chunks.push(ev.data);
      };
      rec.onstop = () => {
        const captured = chunks;
        chunks = [];
        releaseMedia();
        if (!disposed) setElapsedSec(0);
        if (disposed || cancelled) {
          if (!disposed) setPhase('idle');
          return;
        }
        const blob = new Blob(captured, { type: effectiveMime });
        void uploadAudio(blob, effectiveMime);
      };
      rec.onerror = () => {
        releaseMedia();
        if (!disposed) {
          setElapsedSec(0);
          setPhase('idle');
          props.onError?.('Microphone recording failed');
        }
      };
      rec.start(250);
      setElapsedSec(0);
      setPhase('recording');
      const startedAt = Date.now();
      timer = setInterval(() => {
        const sec = Math.floor((Date.now() - startedAt) / 1000);
        setElapsedSec(sec);
        // Auto-stop at 3 minutes so recordings stay well within the 15 MB audio budget.
        if (sec >= 180) stopRecording();
      }, 250);
    } catch {
      releaseMedia();
      if (!disposed) props.onError?.('Your browser could not start audio recording');
    }
  };

  const handleToggle = async () => {
    if (phase() === 'recording') {
      stopRecording();
      return;
    }
    if (phase() === 'transcribing' || acquiring || disposed) return;
    const st = status() ?? (await fetchTranscribeStatus());
    if (disposed) return;
    setStatus(st);
    if (st.available && canRecord()) {
      await startLocalWhisper();
    } else {
      props.onError?.(st.reason ?? 'Local Metal Whisper voice input requires HTTPS / localhost and a microphone.');
    }
  };

  // Show mic button whenever browser can record and local Metal Whisper is available (or still checking).
  const visible = () => canRecord() && (status() === undefined || Boolean(status()?.available));

  return (
    <Show when={visible()}>
      <Switch>
        <Match when={phase() === 'recording'}>
          <div class="voice-active-group" role="group" aria-label="Voice recording">
            <button
              type="button"
              class="voice-pill is-recording"
              title="Tap to finish & transcribe"
              aria-label="Finish voice recording"
              onClick={() => stopRecording()}
            >
              <span class="voice-dot" aria-hidden="true" />
              <span class="voice-timer">{formatSec(elapsedSec())}</span>
            </button>
            <button
              type="button"
              class="voice-cancel-btn"
              title="Cancel recording"
              aria-label="Cancel voice recording"
              onClick={cancelAll}
            >
              ×
            </button>
          </div>
        </Match>
        <Match when={phase() === 'transcribing'}>
          <span class="voice-pill is-busy" aria-live="polite">
            <span class="voice-spinner" aria-hidden="true" />
            <span>Transcribing…</span>
          </span>
        </Match>
        <Match when={phase() === 'idle'}>
          <button
            type="button"
            class="btn voice-btn"
            disabled={props.disabled}
            aria-label="Voice input"
            title={
              status()?.available
                ? `Dictate with local Metal Whisper (${status()!.model ?? 'whisper'})`
                : 'Dictate with local Metal Whisper'
            }
            onClick={() => void handleToggle()}
          >
            <MicGlyph />
          </button>
        </Match>
      </Switch>
    </Show>
  );
}
