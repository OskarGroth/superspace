// Local-first Metal Whisper speech-to-text for Superspace (Mac & iPhone over Tailscale).
//
// Security & privacy invariants:
// - Audio NEVER leaves Oskar's Mac Studio: converted via local `ffmpeg` and transcribed via
//   local `whisper-cli` (Apple Silicon Metal) using `execFile` (zero shell interpolation).
// - Strictly bounded payload size (15 MiB), strict MIME allowlist, private 0700 temp directory
//   cleaned up unconditionally in `finally`, and bounded concurrency to protect GPU memory.

import { execFile } from 'node:child_process';
import { existsSync, readdirSync, statSync } from 'node:fs';
import { chmod, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { homedir, tmpdir } from 'node:os';
import { basename, join } from 'node:path';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);

export const MAX_AUDIO_BYTES = 15 * 1024 * 1024; // 15 MiB
const MIN_REAL_MODEL_BYTES = 10 * 1024 * 1024; // Rejects 575 KB dummy test stubs
const FFMPEG_TIMEOUT_MS = 20_000;
const WHISPER_TIMEOUT_MS = 45_000;
const MAX_CONCURRENT = 2;

const DEFAULT_PROMPT =
  'Superspace, Claude, Codex, Antigravity, Tailscale, TypeScript, Solid, Vitest, GitHub, worktree, diff, pull request.';

interface AudioFormatSpec {
  ext: string;
  /** Explicit ffmpeg input demuxer allowlist (blocks HLS/concat/playlist/external-resource probing). */
  demuxer: string;
}

const ALLOWED_AUDIO_MIMES = new Map<string, AudioFormatSpec>([
  ['audio/webm', { ext: '.webm', demuxer: 'matroska' }],
  ['audio/mp4', { ext: '.m4a', demuxer: 'mov' }],
  ['audio/m4a', { ext: '.m4a', demuxer: 'mov' }],
  ['audio/x-m4a', { ext: '.m4a', demuxer: 'mov' }],
  ['audio/ogg', { ext: '.ogg', demuxer: 'ogg' }],
  ['audio/wav', { ext: '.wav', demuxer: 'wav' }],
  ['audio/x-wav', { ext: '.wav', demuxer: 'wav' }],
  ['audio/wave', { ext: '.wav', demuxer: 'wav' }],
  ['audio/mpeg', { ext: '.mp3', demuxer: 'mp3' }],
  ['audio/mp3', { ext: '.mp3', demuxer: 'mp3' }],
  ['audio/aac', { ext: '.aac', demuxer: 'aac' }],
]);

const MODEL_PRIORITY = ['large-v3-turbo', 'large-v3', 'large', 'medium', 'small', 'base', 'tiny'];

let activeJobs = 0;

export class TranscribeError extends Error {
  status: number;
  constructor(status: number, message: string) {
    super(message);
    this.name = 'TranscribeError';
    this.status = status;
  }
}

export interface TranscribeStatus {
  available: boolean;
  engine: 'whisper-cli' | 'none';
  model?: string;
  reason?: string;
}

export interface TranscribeResult {
  text: string;
  durationMs: number;
  model: string;
}

/** Normalizes a Content-Type header to its base audio MIME and returns the safe temp file extension, or undefined. */
export function audioExtensionForMime(contentType?: string): string | undefined {
  if (!contentType) return undefined;
  const base = contentType.split(';', 1)[0]?.trim().toLowerCase() ?? '';
  return ALLOWED_AUDIO_MIMES.get(base)?.ext;
}

/** Returns the strict ffmpeg input demuxer + extension for an allowed audio MIME type. */
export function audioFormatForMime(contentType?: string): AudioFormatSpec | undefined {
  if (!contentType) return undefined;
  const base = contentType.split(';', 1)[0]?.trim().toLowerCase() ?? '';
  return ALLOWED_AUDIO_MIMES.get(base);
}

/** Sanitizes an optional client vocabulary hint (e.g., active repo name) before passing to whisper-cli `--prompt`. */
export function sanitizePromptHint(hint?: string): string {
  if (!hint) return DEFAULT_PROMPT;
  const cleaned = hint
    .replace(/[\u0000-\u001f\u007f]/g, ' ')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, 140);
  if (!cleaned) return DEFAULT_PROMPT;
  return `${DEFAULT_PROMPT} ${cleaned}`;
}

/** Cleans whisper-cli stdout into crisp, ready-to-insert composer prose (strips silence/music hallucinations). */
export function cleanTranscript(raw: string): string {
  let s = raw
    .replace(/\r\n/g, '\n')
    .replace(/\[(?:BLANK_AUDIO|Silence|silence|Music|music|Applause|applause|Laughter|laughter|INAUDIBLE|inaudible)\]/g, ' ')
    .replace(/\((?:music|silence|applause|laughter|inaudible|blank audio)\)/gi, ' ')
    .replace(/\s+/g, ' ')
    .trim();
  // Suppress standalone punctuation artifacts when Whisper hears pure silence.
  if (/^[.\-,!?\s]+$/.test(s)) s = '';
  return s;
}

function findBinary(name: string, envOverride?: string): string | undefined {
  if (envOverride && existsSync(envOverride)) return envOverride;
  const dirs = [
    ...(process.env.PATH ? process.env.PATH.split(':') : []),
    '/opt/homebrew/bin',
    '/usr/local/bin',
    '/usr/bin',
  ];
  for (const dir of dirs) {
    if (!dir) continue;
    const candidate = join(dir, name);
    try {
      if (statSync(candidate).isFile()) return candidate;
    } catch {
      // Ignore missing candidates.
    }
  }
  return undefined;
}

function modelRank(fileName: string): number {
  const lower = fileName.toLowerCase();
  for (let i = 0; i < MODEL_PRIORITY.length; i++) {
    if (lower.includes(MODEL_PRIORITY[i]!)) return i;
  }
  return MODEL_PRIORITY.length;
}

/** Locates the best installed ggml Whisper model file on disk (skipping `.part` and tiny test stubs). */
export function findWhisperModel(searchDirs?: readonly string[]): string | undefined {
  const override = process.env.SUPERSPACE_WHISPER_MODEL?.trim();
  if (override) {
    try {
      const st = statSync(override);
      if (st.isFile() && st.size >= MIN_REAL_MODEL_BYTES) return override;
    } catch {
      // Fall through to standard directories.
    }
  }
  const dirs = searchDirs ?? [
    join(homedir(), '.cache', 'superspace', 'whisper'),
    join(homedir(), 'Library', 'Application Support', 'Superspace', 'models'),
    '/opt/homebrew/share/whisper.cpp',
    '/usr/local/share/whisper.cpp',
  ];
  const found: { path: string; rank: number; size: number }[] = [];
  for (const dir of dirs) {
    let entries;
    try {
      entries = readdirSync(dir);
    } catch {
      continue;
    }
    for (const name of entries) {
      if (!name.endsWith('.bin') || name.startsWith('for-tests-')) continue;
      const full = join(dir, name);
      try {
        const st = statSync(full);
        if (!st.isFile() || st.size < MIN_REAL_MODEL_BYTES) continue;
        found.push({ path: full, rank: modelRank(name), size: st.size });
      } catch {
        // Ignore unreadable entries.
      }
    }
  }
  found.sort((a, b) => a.rank - b.rank || b.size - a.size);
  return found[0]?.path;
}

/** Reports whether local Metal Whisper transcription is currently ready on this Mac host. */
export function getTranscribeStatus(): TranscribeStatus {
  const whisper = findBinary('whisper-cli', process.env.SUPERSPACE_WHISPER_BIN);
  if (!whisper) {
    return {
      available: false,
      engine: 'none',
      reason: 'Install whisper-cpp (brew install whisper-cpp) for local Metal voice transcription.',
    };
  }
  const ffmpeg = findBinary('ffmpeg', process.env.SUPERSPACE_FFMPEG_BIN);
  if (!ffmpeg) {
    return {
      available: false,
      engine: 'none',
      reason: 'Install ffmpeg (brew install ffmpeg) to decode browser audio.',
    };
  }
  const model = findWhisperModel();
  if (!model) {
    return {
      available: false,
      engine: 'none',
      reason: 'Download a ggml Whisper model (e.g. ggml-large-v3-turbo-q5_0.bin) into ~/.cache/superspace/whisper/.',
    };
  }
  return {
    available: true,
    engine: 'whisper-cli',
    model: basename(model, '.bin'),
  };
}

/** Converts an uploaded audio buffer to 16 kHz mono WAV via ffmpeg and transcribes it locally via Metal whisper-cli. */
export async function transcribeAudio(
  audio: Buffer,
  contentType: string | undefined,
  opts: { hint?: string } = {},
): Promise<TranscribeResult> {
  if (!audio.length) {
    throw new TranscribeError(400, 'Empty audio clip');
  }
  if (audio.length > MAX_AUDIO_BYTES) {
    throw new TranscribeError(413, 'Audio clip is too large (max 15 MB)');
  }
  const fmt = audioFormatForMime(contentType);
  if (!fmt) {
    throw new TranscribeError(415, `Unsupported audio type: ${contentType || 'unknown'}`);
  }

  const whisper = findBinary('whisper-cli', process.env.SUPERSPACE_WHISPER_BIN);
  const ffmpeg = findBinary('ffmpeg', process.env.SUPERSPACE_FFMPEG_BIN);
  const model = findWhisperModel();
  if (!whisper || !ffmpeg || !model) {
    throw new TranscribeError(503, getTranscribeStatus().reason ?? 'Local transcription unavailable');
  }

  if (activeJobs >= MAX_CONCURRENT) {
    throw new TranscribeError(429, 'Transcription busy — try again in a moment');
  }

  activeJobs++;
  const startedAt = Date.now();
  let dir: string | undefined;
  try {
    dir = await mkdtemp(join(tmpdir(), 'ss-voice-'));
    await chmod(dir, 0o700).catch(() => {});
    const inputPath = join(dir, `input${fmt.ext}`);
    const wavPath = join(dir, 'normalized.wav');
    await writeFile(inputPath, audio, { mode: 0o600 });

    // Confine ffmpeg strictly to local `file` protocol and the exact MIME-matched self-contained demuxer,
    // stripping any non-audio streams (`-vn -sn -dn -map 0:a:0`) so playlists/URLs can never be probed.
    try {
      await execFileAsync(
        ffmpeg,
        [
          '-nostdin',
          '-hide_banner',
          '-loglevel',
          'error',
          '-protocol_whitelist',
          'file',
          '-f',
          fmt.demuxer,
          '-y',
          '-i',
          inputPath,
          '-vn',
          '-sn',
          '-dn',
          '-map',
          '0:a:0',
          '-ar',
          '16000',
          '-ac',
          '1',
          '-c:a',
          'pcm_s16le',
          wavPath,
        ],
        { timeout: FFMPEG_TIMEOUT_MS, maxBuffer: 2 * 1024 * 1024 },
      );
    } catch {
      throw new TranscribeError(422, 'Could not decode recorded audio clip');
    }

    const prompt = sanitizePromptHint(opts.hint);
    let stdout = '';
    try {
      const res = await execFileAsync(
        whisper,
        ['-m', model, '-f', wavPath, '-l', 'auto', '-np', '-nt', '-sns', '--prompt', prompt],
        { timeout: WHISPER_TIMEOUT_MS, maxBuffer: 4 * 1024 * 1024 },
      );
      stdout = res.stdout ?? '';
    } catch {
      throw new TranscribeError(500, 'Local Whisper transcription failed');
    }

    return {
      text: cleanTranscript(stdout),
      durationMs: Date.now() - startedAt,
      model: basename(model, '.bin'),
    };
  } finally {
    activeJobs--;
    if (dir) await rm(dir, { recursive: true, force: true }).catch(() => {});
  }
}
