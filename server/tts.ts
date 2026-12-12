// Local-first Mac Studio TTS bridge: canonical spoken-text sanitizer + supervisor for the
// resident native Swift MLX helper (`superspace-tts-helper`) over an owner-only 0700 Unix socket.
//
// Zero Python, zero cloud API keys, zero audio leaving the user's Tailscale network.

import { spawn, type ChildProcess } from 'node:child_process';
import { existsSync } from 'node:fs';
import { request as httpRequest, type IncomingMessage, type ServerResponse } from 'node:http';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

export const MAX_TTS_TEXT_CHARS = 2400;
export const MAX_RAW_TTS_INPUT_CHARS = 65_536;
const MAX_CONCURRENT_TTS = 2;
const DEFAULT_SAMPLE_RATE = 24_000;
const ALLOWED_VOICES = new Set(['ari', 'jarvis', 'alba', 'marius', 'javert', 'jean']);

/**
 * Truncates text on Unicode code-point boundaries (never splitting a UTF-16 surrogate pair)
 * and strips lone surrogates before percent-encoding for HTTP response headers.
 */
export function safeEncodeHeaderText(raw: string, maxCodePoints = 600): string {
  // Strip/replace lone UTF-16 surrogates and truncate strictly on Unicode scalar boundaries
  // so `encodeURIComponent` never throws URIError even at an emoji boundary.
  let out = '';
  let count = 0;
  for (let i = 0; i < raw.length && count < maxCodePoints; i++) {
    const code = raw.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff) {
      const next = i + 1 < raw.length ? raw.charCodeAt(i + 1) : 0;
      if (next >= 0xdc00 && next <= 0xdfff) {
        out += raw[i] + raw[i + 1];
        i++;
      } else {
        out += '\uFFFD';
      }
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      out += '\uFFFD';
    } else {
      out += raw[i];
    }
    count++;
  }
  return encodeURIComponent(out);
}

export interface SanitizeSpeechOptions {
  /** Cap automatic voice replies to a concise spoken verdict (default true). */
  summaryMode?: boolean;
  maxSentences?: number;
  maxWords?: number;
}

/**
 * Converts an agent's Markdown reply into calm, natural spoken prose suitable for Jarvis-style
 * voice-back: strips code blocks, tables, URLs, raw markdown tokens, and long file paths, and
 * optionally trims automatic readouts to a concise 1-3 sentence spoken verdict.
 */
export function sanitizeTextForSpeech(raw: string, opts?: SanitizeSpeechOptions): string {
  const original = raw.trim();
  if (!original) return '';

  const summaryMode = opts?.summaryMode !== false;
  const maxSentences = Math.max(1, Math.min(12, opts?.maxSentences ?? (summaryMode ? 3 : 10)));
  const maxWords = Math.max(12, Math.min(350, opts?.maxWords ?? (summaryMode ? 58 : 260)));

  let s = original;

  // 1. Remove fenced code blocks completely (never read code aloud)
  s = s.replace(/```[\s\S]*?```/g, ' ');
  s = s.replace(/~~~[\s\S]*?~~~/g, ' ');

  // 2. Remove HTML / custom embed tags (e.g. <agent-embed ...>, <details>)
  s = s.replace(/<[^>]+>/g, ' ');

  // 3. Remove Markdown tables (lines starting and containing pipes)
  s = s
    .split('\n')
    .filter((line) => {
      const t = line.trim();
      if (!t) return true;
      if (t.startsWith('|') && t.includes('|', 1)) return false;
      if (/^[-:| ]+$/.test(t) && t.includes('|')) return false;
      if (/^[-*_]{3,}$/.test(t)) return false;
      return true;
    })
    .join('\n');

  // 4. Convert Markdown images & links: ![alt](url) -> '', [label](url) -> label
  s = s.replace(/!\[[^\]]*\]\([^)]*\)/g, ' ');
  s = s.replace(/\[([^\]]+)\]\([^)]*\)/g, '$1');

  // 5. Strip bare URLs (http/https/file/ws)
  s = s.replace(/\b(?:https?|file|wss?):\/\/\S+/gi, ' ');

  // 6. Clean inline code spans: keep concise names, drop long commands/JSON blobs
  s = s.replace(/`([^`\n]+)`/g, (_m, inner: string) => {
    const clean = inner.trim();
    if (!clean) return ' ';
    if (clean.length > 42 || /[{}[\];<>|&]/.test(clean)) return ' ';
    // Shorten paths like /Users/oskar/.../AppWindow.swift -> AppWindow.swift
    if (clean.includes('/')) {
      const base = clean.split('/').filter(Boolean).pop() ?? '';
      return base && base.length <= 36 ? ` ${base} ` : ' ';
    }
    return ` ${clean} `;
  });

  // 7. Shorten bare absolute macOS/Unix file paths in prose
  s = s.replace(/(?:~\/|\/(?:Users|Applications|System|Library|tmp|var|opt)\/)[^\s,;:)]+/g, (match) => {
    const base = match.split('/').filter(Boolean).pop() ?? '';
    return base && base.length <= 36 ? base : '';
  });

  // 8. Strip Markdown block markers (headings, blockquotes, list bullets, emphasis)
  s = s.replace(/^[ \t]*#{1,6}[ \t]+/gm, '');
  s = s.replace(/^[ \t]*>[ \t]?/gm, '');
  s = s.replace(/^[ \t]*(?:[-*+•]|\d+\.)[ \t]+/gm, '');
  s = s.replace(/(\*\*|__|~~|\*)/g, '');

  // 9. Turn line breaks into smooth flow (commas for short list/fragment lines, periods for sentences)
  const lines = s
    .split(/\n+/)
    .map((l) => l.replace(/\s+/g, ' ').trim())
    .filter(Boolean);

  let joined = '';
  for (const line of lines) {
    if (!joined) {
      joined = line;
    } else if (/[.!?…]$/.test(joined)) {
      joined += ' ' + line;
    } else if (/:$/.test(joined)) {
      joined = joined.slice(0, -1) + ', ' + line;
    } else if (line.split(/\s+/).length <= 8 && joined.split(/\s+/).length <= 12) {
      joined += ', ' + line;
    } else {
      joined += '. ' + line;
    }
  }

  joined = joined
    .replace(/\s*[—–]\s*/g, ', ')
    .replace(/\s+([.,!?;:])/g, '$1')
    .replace(/([.,!?]){2,}/g, '$1')
    .replace(/\s+/g, ' ')
    .trim();

  if (!joined) {
    return 'The details are on screen.';
  }

  // 10. Split into sentences and cap cleanly for natural voice-back length
  const sentences = splitIntoSentences(joined);
  const picked: string[] = [];
  let words = 0;
  for (const sent of sentences) {
    const w = sent.split(/\s+/).filter(Boolean).length;
    if (picked.length > 0 && (picked.length >= maxSentences || words + w > maxWords)) {
      break;
    }
    if (picked.length === 0 && w > maxWords) {
      const clipped = sent.split(/\s+/).slice(0, maxWords).join(' ').replace(/[,;:\-—]+$/, '');
      picked.push(/[.!?]$/.test(clipped) ? clipped : `${clipped}.`);
      words = maxWords;
      break;
    }
    picked.push(sent);
    words += w;
  }

  return picked.join(' ').trim();
}

function splitIntoSentences(text: string): string[] {
  const out: string[] = [];
  let start = 0;
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    if (ch === '.' || ch === '!' || ch === '?') {
      const next = text[i + 1];
      // Avoid splitting decimals / file extensions like 0.8s or AppWindow.swift
      const prev = i > 0 ? text[i - 1] : '';
      if (ch === '.' && next && /[A-Za-z0-9]/.test(next)) continue;
      if (ch === '.' && /\d/.test(prev) && next && /\d/.test(next)) continue;
      if (next === undefined || /\s/.test(next)) {
        const piece = text.slice(start, i + 1).trim();
        if (piece) out.push(piece);
        start = i + 1;
      }
    }
  }
  const tail = text.slice(start).trim();
  if (tail) out.push(tail);
  return out;
}

export class TtsError extends Error {
  readonly status: number;
  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

export interface TtsHelperHealth {
  available: boolean;
  status: 'ready' | 'warming' | 'stopped' | 'missing' | 'error';
  sampleRate: number;
  pocketLoaded: boolean;
  omniVoiceLoaded: boolean;
  hasJarvisRef: boolean;
  binaryPath: string | null;
  lastError?: string;
}

const REPO_ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');

export class TtsBridge {
  private readonly stateDir: string;
  private readonly socketPath: string;
  private child: ChildProcess | null = null;
  private spawning: Promise<boolean> | null = null;
  private activeStreams = 0;
  private closed = false;

  constructor(opts: { stateDir: string; socketPath?: string }) {
    this.stateDir = opts.stateDir;
    this.socketPath = opts.socketPath ?? process.env.SUPERSPACE_TTS_SOCKET ?? join(opts.stateDir, 'tts-helper.sock');
  }

  resolveBinaryPath(): string | null {
    const candidates = [
      process.env.SUPERSPACE_TTS_HELPER_BIN,
      join(this.stateDir, 'tts-helper', 'superspace-tts-helper'),
      join(REPO_ROOT, 'tools', 'tts-helper', 'dist', 'superspace-tts-helper'),
    ].filter((p): p is string => typeof p === 'string' && p.length > 0);
    for (const p of candidates) {
      if (existsSync(p)) return p;
    }
    return null;
  }

  /** Pre-warms the resident native Swift MLX TTS daemon in the background if installed. */
  warmStart(): void {
    if (this.closed) return;
    if (!this.resolveBinaryPath()) return;
    void this.ensureRunning().catch(() => {});
  }

  async getStatus(): Promise<TtsHelperHealth> {
    const bin = this.resolveBinaryPath();
    const health = await this.probeHealth(600);
    if (health) {
      return {
        available: health.status === 'ready',
        status: health.status === 'ready' ? 'ready' : health.status === 'warming' ? 'warming' : 'error',
        sampleRate: health.sampleRate ?? DEFAULT_SAMPLE_RATE,
        pocketLoaded: health.pocketLoaded === true,
        omniVoiceLoaded: health.omniVoiceLoaded === true,
        hasJarvisRef: health.hasJarvisRef === true,
        binaryPath: bin,
        ...(health.lastError ? { lastError: health.lastError } : {}),
      };
    }
    if (!bin) {
      return {
        available: false,
        status: 'missing',
        sampleRate: DEFAULT_SAMPLE_RATE,
        pocketLoaded: false,
        omniVoiceLoaded: false,
        hasJarvisRef: false,
        binaryPath: null,
      };
    }
    return {
      available: false,
      status: 'stopped',
      sampleRate: DEFAULT_SAMPLE_RATE,
      pocketLoaded: false,
      omniVoiceLoaded: false,
      hasJarvisRef: false,
      binaryPath: bin,
    };
  }

  async streamSynthesize(
    body: { text?: unknown; voice?: unknown; language?: unknown; sanitize?: unknown; summaryMode?: unknown; maxSentences?: unknown },
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<void> {
    const rawText = typeof body.text === 'string' ? body.text.trim() : '';
    if (!rawText) throw new TtsError(400, 'Provide text to synthesize.');
    if (rawText.length > MAX_RAW_TTS_INPUT_CHARS) {
      throw new TtsError(400, `Raw text exceeds ${MAX_RAW_TTS_INPUT_CHARS} characters.`);
    }

    const shouldSanitize = body.sanitize !== false;
    const maxSentences =
      typeof body.maxSentences === 'number' && Number.isFinite(body.maxSentences)
        ? Math.max(1, Math.min(12, Math.floor(body.maxSentences)))
        : undefined;
    const summaryMode = body.summaryMode === true;
    let spokenText = shouldSanitize
      ? sanitizeTextForSpeech(rawText, { summaryMode, maxSentences })
      : rawText;

    if (!spokenText) {
      res.writeHead(204);
      res.end();
      return;
    }
    if (spokenText.length > MAX_TTS_TEXT_CHARS) {
      spokenText = spokenText.slice(0, MAX_TTS_TEXT_CHARS).replace(/\s+\S*$/, '').trim();
    }

    const rawVoice = typeof body.voice === 'string' ? body.voice.trim().toLowerCase() : 'jarvis';
    const voice = ALLOWED_VOICES.has(rawVoice) ? rawVoice : 'jarvis';
    const language =
      typeof body.language === 'string' && /^[a-z-]{2,12}$/i.test(body.language.trim())
        ? body.language.trim().toLowerCase()
        : 'auto';

    // Reserve concurrency slot synchronously BEFORE any `await` so simultaneous requests cannot race past MAX_CONCURRENT_TTS.
    if (this.activeStreams >= MAX_CONCURRENT_TTS) {
      throw new TtsError(429, 'Voice synthesis is busy; try again in a moment.');
    }
    this.activeStreams++;

    try {
      const ok = await this.ensureRunning();
      if (!ok) {
        throw new TtsError(503, 'Superspace native MLX TTS helper is not installed or failed to start on this host.');
      }

      // Wait briefly if model is still finishing initial warmup (~1-5s right after host boot)
      for (let i = 0; i < 40; i++) {
        if (res.destroyed) return;
        const h = await this.probeHealth(500);
        if (h?.status === 'ready') break;
        if (h?.status === 'error') {
          throw new TtsError(503, h.lastError ?? 'TTS helper failed to initialize Pocket-TTS.');
        }
        await new Promise((r) => setTimeout(r, 250));
      }

      if (res.destroyed) return;
      const payload = JSON.stringify({ text: spokenText, voice, language });
      const spokenHeader = safeEncodeHeaderText(spokenText, 600);

      await new Promise<void>((resolve, reject) => {
        let settled = false;
        const done = (err?: Error) => {
          if (settled) return;
          settled = true;
          if (err) reject(err);
          else resolve();
        };

        const upstream = httpRequest(
          {
            socketPath: this.socketPath,
            path: '/synthesize',
            method: 'POST',
            headers: {
              'content-type': 'application/json',
              'content-length': Buffer.byteLength(payload),
            },
          },
          (upRes) => {
            const code = upRes.statusCode ?? 500;
            if (code !== 200) {
              const chunks: Buffer[] = [];
              upRes.on('data', (c: Buffer) => chunks.push(c));
              upRes.on('end', () => {
                const msg = Buffer.concat(chunks).toString('utf8').slice(0, 240);
                done(new TtsError(502, `TTS helper returned HTTP ${code}${msg ? `: ${msg}` : ''}`));
              });
              return;
            }

            const sr = String(upRes.headers['x-sample-rate'] ?? DEFAULT_SAMPLE_RATE);
            res.writeHead(200, {
              'content-type': `audio/pcm; rate=${sr}; channels=1; encoding=s16le`,
              'cache-control': 'no-store',
              'x-superspace-tts-sample-rate': sr,
              'x-superspace-tts-voice': voice,
              'x-superspace-tts-spoken': spokenHeader,
            });
            res.flushHeaders?.();

            upRes.on('data', (chunk: Buffer) => {
              if (!res.destroyed && !res.writableEnded) {
                res.write(chunk);
              }
            });
            upRes.on('end', () => {
              if (!res.destroyed && !res.writableEnded) res.end();
              done();
            });
            upRes.on('error', (err) => {
              if (!res.destroyed && !res.writableEnded) res.end();
              done(err);
            });
          },
        );

        upstream.on('error', (err) => {
          if (!res.headersSent) {
            done(new TtsError(503, `Could not reach TTS helper: ${err.message}`));
          } else {
            if (!res.destroyed && !res.writableEnded) res.end();
            done();
          }
        });

        // Instant barge-in cancellation: in Node 18+, `req` emits 'close' as soon as the POST body
        // is consumed, so we listen strictly on `res` ('close' before `writableEnded` = true client disconnect).
        const onClientAbort = () => {
          if (!res.writableEnded) {
            upstream.destroy();
            done();
          }
        };
        res.once('close', onClientAbort);

        upstream.write(payload);
        upstream.end();
      });
    } finally {
      this.activeStreams = Math.max(0, this.activeStreams - 1);
    }
  }

  shutdown(): void {
    this.closed = true;
    if (this.child && !this.child.killed) {
      try {
        this.child.kill('SIGTERM');
      } catch {
        // ignore
      }
      this.child = null;
    }
  }

  private async ensureRunning(): Promise<boolean> {
    if (this.closed) return false;
    if (await this.probeHealth(400)) return true;

    const bin = this.resolveBinaryPath();
    if (!bin) return false;

    if (!this.spawning) {
      this.spawning = (async () => {
        const voicesDir = join(dirname(bin), 'Voices');
        const child = spawn(bin, ['--socket', this.socketPath, '--voices-dir', voicesDir], {
          stdio: ['ignore', 'ignore', 'pipe'],
          env: { ...process.env },
        });
        this.child = child;
        child.stderr?.on('data', (d: Buffer) => {
          const line = d.toString('utf8').trim();
          if (line) console.log(line);
        });
        child.once('exit', () => {
          if (this.child === child) this.child = null;
        });

        // Wait up to 6s for the Unix socket to accept /health
        for (let i = 0; i < 30; i++) {
          if (this.closed) return false;
          if (await this.probeHealth(300)) return true;
          await new Promise((r) => setTimeout(r, 200));
        }
        return false;
      })().finally(() => {
        this.spawning = null;
      });
    }
    return this.spawning;
  }

  private probeHealth(timeoutMs: number): Promise<{
    ok?: boolean;
    status?: string;
    sampleRate?: number;
    pocketLoaded?: boolean;
    omniVoiceLoaded?: boolean;
    hasJarvisRef?: boolean;
    lastError?: string;
  } | null> {
    return new Promise((resolve) => {
      let finished = false;
      const done = (val: ReturnType<typeof JSON.parse> | null) => {
        if (finished) return;
        finished = true;
        resolve(val);
      };
      const req = httpRequest(
        {
          socketPath: this.socketPath,
          path: '/health',
          method: 'GET',
          timeout: timeoutMs,
        },
        (res) => {
          const chunks: Buffer[] = [];
          res.on('data', (c: Buffer) => chunks.push(c));
          res.on('end', () => {
            try {
              done(JSON.parse(Buffer.concat(chunks).toString('utf8')));
            } catch {
              done(null);
            }
          });
        },
      );
      req.on('error', () => done(null));
      req.on('timeout', () => {
        req.destroy();
        done(null);
      });
      req.end();
    });
  }
}
