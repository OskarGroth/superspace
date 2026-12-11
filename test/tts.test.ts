import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { unlinkSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import { safeEncodeHeaderText, sanitizeTextForSpeech, TtsBridge } from '../server/tts.ts';

describe('sanitizeTextForSpeech', () => {
  it('strips markdown syntax, fenced code blocks, tables, URLs, and long file paths while keeping calm prose', () => {
    const raw = `
## Done — Fixed the Audio Bridge

I updated [AppWindow.swift](file:///Users/oskar/superspace/apps/macos/Sources/SuperspaceMetal/AppWindow.swift) and verified everything on your MBP.

| Check | Result |
| --- | --- |
| Tests | 36/36 |

\`\`\`swift
func hiddenCode() { print("never read aloud") }
\`\`\`

See https://example.com/docs for more details and inspect \`/Users/oskar/superspace/server/tts.ts\`.
`;
    const spoken = sanitizeTextForSpeech(raw, { summaryMode: true, maxSentences: 3 });
    expect(spoken).not.toContain('```');
    expect(spoken).not.toContain('hiddenCode');
    expect(spoken).not.toContain('https://');
    expect(spoken).not.toContain('/Users/oskar');
    expect(spoken).not.toContain('| Check');
    expect(spoken).not.toContain('##');
    expect(spoken).toContain('AppWindow.swift');
    expect(spoken).toContain('verified everything on your MBP');
  });

  it('returns a neutral non-misleading fallback cue when the reply consists only of code or tables', () => {
    const raw = '```ts\nconst x = 42;\n```';
    expect(sanitizeTextForSpeech(raw)).toBe('The details are on screen.');
  });

  it('caps automatic spoken replies cleanly to maxSentences and preserves decimal numbers', () => {
    const raw =
      'Build passed in 0.8s. Signal is live in your space. All 36 tests are green. Fourth sentence should be trimmed. Fifth sentence also trimmed.';
    const spoken = sanitizeTextForSpeech(raw, { summaryMode: true, maxSentences: 3 });
    expect(spoken).toBe('Build passed in 0.8s. Signal is live in your space. All 36 tests are green.');
  });
});

describe('TtsBridge HTTP streaming', () => {
  it('streams PCM chunks cleanly over HTTP after the POST JSON body has been fully read', async () => {
    const sock = join(tmpdir(), `superspace-tts-test-${process.pid}-${Date.now()}.sock`);
    const pcmPayload = Buffer.alloc(4800, 0x2a);

    const helper = createServer((req, res) => {
      if (req.url === '/health') {
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ ok: true, status: 'ready', sampleRate: 24000, pocketLoaded: true, hasJarvisRef: true }));
        return;
      }
      if (req.url === '/synthesize') {
        const chunks: Buffer[] = [];
        req.on('data', (c: Buffer) => chunks.push(c));
        req.on('end', () => {
          res.writeHead(200, {
            'content-type': 'audio/pcm; rate=24000; channels=1; encoding=s16le',
            'x-sample-rate': '24000',
          });
          res.write(pcmPayload.subarray(0, 2400));
          setTimeout(() => {
            res.write(pcmPayload.subarray(2400));
            res.end();
          }, 15);
        });
        return;
      }
      res.writeHead(404).end();
    });

    await new Promise<void>((r) => helper.listen(sock, r));
    const bridge = new TtsBridge({ stateDir: tmpdir(), socketPath: sock });

    const api = createServer((req, res) => {
      const bodyChunks: Buffer[] = [];
      req.on('data', (c: Buffer) => bodyChunks.push(c));
      req.on('end', () => {
        const parsed = JSON.parse(Buffer.concat(bodyChunks).toString('utf8'));
        void bridge.streamSynthesize(parsed, req, res);
      });
    });

    await new Promise<void>((r) => api.listen(0, '127.0.0.1', r));
    const addr = api.address();
    const port = typeof addr === 'object' && addr ? addr.port : 0;

    try {
      const resp = await fetch(`http://127.0.0.1:${port}/api/tts/stream`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({
          text: `${'```ts\n' + 'x'.repeat(3000) + '\n```\n'}Hello from Jarvis. This manual speak reply has more than three words and arrives cleanly even when the raw markdown exceeded 2400 characters.`,
          voice: 'jarvis',
          sanitize: true,
          summaryMode: false,
        }),
      });
      expect(resp.status).toBe(200);
      expect(resp.headers.get('x-superspace-tts-sample-rate')).toBe('24000');
      expect(decodeURIComponent(resp.headers.get('x-superspace-tts-spoken') ?? '')).toContain('Hello from Jarvis.');
      const bytes = Buffer.from(await resp.arrayBuffer());
      expect(bytes.length).toBe(pcmPayload.length);
      expect(bytes.equals(pcmPayload)).toBe(true);
    } finally {
      bridge.shutdown();
      await new Promise<void>((r) => api.close(() => r()));
      await new Promise<void>((r) => helper.close(() => r()));
      try {
        unlinkSync(sock);
      } catch {
        // ignore
      }
    }
  });

  it('safeEncodeHeaderText never throws URIError when truncation hits a surrogate-pair emoji or lone surrogate', () => {
    const boundaryText = 'a'.repeat(599) + '🚀🔥✨' + ' tail';
    const encoded = safeEncodeHeaderText(boundaryText, 600);
    expect(decodeURIComponent(encoded)).toBe('a'.repeat(599) + '🚀');

    const loneSurrogate = 'ok \uD83D end';
    expect(() => safeEncodeHeaderText(loneSurrogate, 600)).not.toThrow();
  });
});
