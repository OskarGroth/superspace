import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { linkSync, mkdtempSync, mkdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { createServer, type Server } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  FilePreviewError,
  MAX_TEXT_PREVIEW_BYTES,
  readFilePreviewMeta,
  resolveWorkspaceFile,
  streamFilePreview,
  validateFilePreviewTarget,
} from '../server/filePreview.ts';

// Minimal valid magic-byte fixtures for media verification.
const PNG_BYTES = Buffer.concat([
  Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
  Buffer.from('0123456789abcdefghijklmnopqrstuvwxyz'),
]);
const JPEG_BYTES = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46]);
const GIF_BYTES = Buffer.from('GIF89a\x01\x00\x01\x00\x80\x00\x00');
const WEBP_BYTES = Buffer.from('RIFF\x1a\x00\x00\x00WEBPVP8 ');
const AVIF_BYTES = Buffer.from([
  0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, // size=24, 'ftyp'
  0x61, 0x76, 0x69, 0x66, // major 'avif'
  0x00, 0x00, 0x00, 0x00, // minor
  0x6d, 0x69, 0x66, 0x31, 0x61, 0x76, 0x69, 0x66, // compatible
]);
const MP4_BYTES = Buffer.from([
  0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, // 'ftyp'
  0x69, 0x73, 0x6f, 0x6d, // 'isom'
  0x00, 0x00, 0x02, 0x00,
  0x69, 0x73, 0x6f, 0x6d, 0x6d, 0x70, 0x34, 0x31,
  ...Buffer.from('MP4PAYLOAD_0123456789'),
]);
const WEBM_BYTES = Buffer.from([0x1a, 0x45, 0xdf, 0xa3, 0x9f, 0x42, 0x86, 0x81]);
const MP3_BYTES = Buffer.from([0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]);
const WAV_BYTES = Buffer.from('RIFF\x24\x00\x00\x00WAVEfmt ');
const OGG_BYTES = Buffer.from('OggS\x00\x02\x00\x00');
const M4A_BYTES = Buffer.from([
  0x00, 0x00, 0x00, 0x14, 0x66, 0x74, 0x79, 0x70,
  0x4d, 0x34, 0x41, 0x20, // 'M4A '
  0x00, 0x00, 0x00, 0x00,
  0x4d, 0x34, 0x41, 0x20,
]);
const PDF_BYTES = Buffer.from('%PDF-1.7\n1 0 obj\n<<>>\nendobj\n%%EOF\n');

describe('Hardened workspace file previews', () => {
  let rootDir: string;
  let outsideDir: string;
  let guardedDir: string;
  let server: Server;
  let baseUrl: string;

  beforeAll(async () => {
    rootDir = mkdtempSync(join(tmpdir(), 'sp-fileprev-root-'));
    outsideDir = mkdtempSync(join(tmpdir(), 'sp-fileprev-out-'));
    guardedDir = join(rootDir, '.superspace');

    mkdirSync(join(rootDir, 'assets'), { recursive: true });
    mkdirSync(join(rootDir, '.git'), { recursive: true });
    mkdirSync(guardedDir, { recursive: true });

    // Valid files.
    writeFileSync(join(rootDir, 'assets', 'shot.png'), PNG_BYTES);
    writeFileSync(join(rootDir, 'assets', 'photo.jpg'), JPEG_BYTES);
    writeFileSync(join(rootDir, 'assets', 'anim.gif'), GIF_BYTES);
    writeFileSync(join(rootDir, 'assets', 'pic.webp'), WEBP_BYTES);
    writeFileSync(join(rootDir, 'assets', 'modern.avif'), AVIF_BYTES);
    writeFileSync(join(rootDir, 'assets', 'clip.mp4'), MP4_BYTES);
    writeFileSync(join(rootDir, 'assets', 'clip.webm'), WEBM_BYTES);
    writeFileSync(join(rootDir, 'assets', 'track.mp3'), MP3_BYTES);
    writeFileSync(join(rootDir, 'assets', 'sound.wav'), WAV_BYTES);
    writeFileSync(join(rootDir, 'assets', 'voice.ogg'), OGG_BYTES);
    writeFileSync(join(rootDir, 'assets', 'memo.m4a'), M4A_BYTES);
    writeFileSync(join(rootDir, 'assets', 'spec.pdf'), PDF_BYTES);
    writeFileSync(join(rootDir, 'widget.html'), '<div>Interactive</div><script>1+1</script>');
    writeFileSync(join(rootDir, 'icon.svg'), '<svg viewBox="0 0 10 10"><circle cx="5" cy="5" r="4"/></svg>');
    writeFileSync(join(rootDir, 'arch.mmd'), 'flowchart TD\n  A --> B');
    writeFileSync(join(rootDir, 'app.ts'), 'export const answer = 42;\n');

    // Spoofed & edge files.
    writeFileSync(join(rootDir, 'evil.png'), '<html><script>alert(1)</script></html>');
    writeFileSync(join(rootDir, 'fake.pdf'), '<html>not a pdf</html>');
    writeFileSync(join(rootDir, 'binary-masquerade.html'), PNG_BYTES);
    writeFileSync(join(rootDir, 'late-nul.ts'), Buffer.concat([Buffer.alloc(5000, 0x61), Buffer.from([0x00, 0x62])]));
    writeFileSync(join(rootDir, 'unknown.bin'), Buffer.from([0xde, 0xad, 0xbe, 0xef]));

    // Oversized text files (> 512 KiB).
    writeFileSync(join(rootDir, 'huge.html'), `<div>${'x'.repeat(MAX_TEXT_PREVIEW_BYTES + 128)}</div>`);
    // Place a 3-byte UTF-8 char (€ = E2 82 AC) straddling the 512 KiB boundary.
    const bigPrefix = Buffer.alloc(MAX_TEXT_PREVIEW_BYTES - 1, 0x61);
    writeFileSync(join(rootDir, 'huge.ts'), Buffer.concat([bigPrefix, Buffer.from('€tail', 'utf8')]));

    // Sensitive & symlink fixtures.
    writeFileSync(join(rootDir, '.git', 'config'), '[core]\n\trepositoryformatversion = 0\n');
    writeFileSync(join(guardedDir, 'secret.txt'), 'TOP_SECRET_KEY');
    writeFileSync(join(outsideDir, 'outside.txt'), 'OUTSIDE_SECRET');
    symlinkSync(join(outsideDir, 'outside.txt'), join(rootDir, 'escape-link.txt'));
    symlinkSync(join(rootDir, 'app.ts'), join(rootDir, 'internal-link.ts'));
    symlinkSync(outsideDir, join(rootDir, 'linked-dir'));

    // Real HTTP test server exercising streamFilePreview.
    server = createServer(async (req, res) => {
      const url = new URL(req.url ?? '/', 'http://127.0.0.1');
      const rel = url.searchParams.get('path') ?? '';
      try {
        if (url.searchParams.get('meta') === '1') {
          const meta = await readFilePreviewMeta(rootDir, rel, [guardedDir]);
          res.writeHead(200, { 'content-type': 'application/json' });
          res.end(JSON.stringify(meta));
          return;
        }
        await streamFilePreview(req, res, rootDir, rel, [guardedDir]);
      } catch (err) {
        if (err instanceof FilePreviewError) {
          res.writeHead(err.status, { 'content-type': 'application/json' });
          res.end(JSON.stringify({ error: err.message }));
          return;
        }
        res.writeHead(500);
        res.end('Internal error');
      }
    });
    await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
    const addr = server.address();
    if (!addr || typeof addr === 'string') throw new Error('Failed to bind test server');
    baseUrl = `http://127.0.0.1:${addr.port}`;
  });

  afterAll(async () => {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(rootDir, { recursive: true, force: true });
    rmSync(outsideDir, { recursive: true, force: true });
  });

  it('validates FilePreviewTarget payloads strictly', () => {
    expect(validateFilePreviewTarget(JSON.stringify({ path: 'assets/shot.png', kind: 'image', mime: 'image/png' }))).toEqual({
      path: 'assets/shot.png',
      kind: 'image',
      mime: 'image/png',
    });
    expect(() => validateFilePreviewTarget('not-json')).toThrow(FilePreviewError);
    expect(() => validateFilePreviewTarget({ path: '' })).toThrow(FilePreviewError);
    expect(() => validateFilePreviewTarget({ path: '/etc/passwd' })).toThrow(FilePreviewError);
    expect(() => validateFilePreviewTarget({ path: '../outside.txt' })).toThrow(FilePreviewError);
    expect(() => validateFilePreviewTarget({ path: 'a\x00b.txt' })).toThrow(FilePreviewError);
    expect(() => validateFilePreviewTarget({ path: '.git/config' })).toThrow(FilePreviewError);
    expect(() => validateFilePreviewTarget({ path: 'app.ts', kind: 'exe' })).toThrow(FilePreviewError);
  });

  it('blocks path traversal, .git, symlinks, directories, and guarded directories', async () => {
    const cases: [string, number][] = [
      ['', 400],
      ['/etc/passwd', 400],
      ['../outside.txt', 400],
      ['assets/../../outside.txt', 400],
      ['app.ts\x00.png', 400],
      ['.git/config', 403],
      ['.GIT/config', 403],
      ['.superspace/secret.txt', 403],
      ['escape-link.txt', 403],
      ['internal-link.ts', 403],
      ['linked-dir/outside.txt', 403],
      ['assets', 403],
      ['missing.png', 404],
    ];

    for (const [rel, expectedStatus] of cases) {
      await expect(resolveWorkspaceFile(rootDir, rel, [guardedDir])).rejects.toMatchObject({
        status: expectedStatus,
      });
    }

    // Root directory inside a guarded dir is also rejected.
    await expect(resolveWorkspaceFile(guardedDir, 'secret.txt', [guardedDir])).rejects.toMatchObject({
      status: 403,
    });

    // Valid regular file outside guardedDir succeeds and returns an open handle.
    const ok = await resolveWorkspaceFile(rootDir, 'assets/shot.png', [guardedDir]);
    try {
      expect(ok.name).toBe('shot.png');
      expect(ok.size).toBe(PNG_BYTES.length);
    } finally {
      await ok.fh.close();
    }
  });

  it('verifies magic bytes across images, video, audio, PDF, and rejects spoofed or binary-as-text files', async () => {
    const expected: [string, string, string][] = [
      ['assets/shot.png', 'image', 'image/png'],
      ['assets/photo.jpg', 'image', 'image/jpeg'],
      ['assets/anim.gif', 'image', 'image/gif'],
      ['assets/pic.webp', 'image', 'image/webp'],
      ['assets/modern.avif', 'image', 'image/avif'],
      ['assets/clip.mp4', 'video', 'video/mp4'],
      ['assets/clip.webm', 'video', 'video/webm'],
      ['assets/track.mp3', 'audio', 'audio/mpeg'],
      ['assets/sound.wav', 'audio', 'audio/wav'],
      ['assets/voice.ogg', 'audio', 'audio/ogg'],
      ['assets/memo.m4a', 'audio', 'audio/mp4'],
      ['assets/spec.pdf', 'pdf', 'application/pdf'],
    ];

    for (const [rel, kind, mime] of expected) {
      const meta = await readFilePreviewMeta(rootDir, rel, [guardedDir]);
      expect(meta.kind).toBe(kind);
      expect(meta.mime).toBe(mime);
      expect(meta.text).toBeUndefined();
    }

    // Inline text/sandboxed kinds returned via meta.
    const htmlMeta = await readFilePreviewMeta(rootDir, 'widget.html', [guardedDir]);
    expect(htmlMeta.kind).toBe('html');
    expect(htmlMeta.text).toContain('Interactive');

    const svgMeta = await readFilePreviewMeta(rootDir, 'icon.svg', [guardedDir]);
    expect(svgMeta.kind).toBe('svg');
    expect(svgMeta.text).toContain('<svg');

    const mmdMeta = await readFilePreviewMeta(rootDir, 'arch.mmd', [guardedDir]);
    expect(mmdMeta.kind).toBe('mermaid');
    expect(mmdMeta.text).toContain('flowchart TD');

    const codeMeta = await readFilePreviewMeta(rootDir, 'app.ts', [guardedDir]);
    expect(codeMeta.kind).toBe('code');
    expect(codeMeta.text).toContain('answer = 42');

    // Spoofed media & binary-as-text rejected with 415.
    for (const bad of ['evil.png', 'fake.pdf', 'binary-masquerade.html', 'late-nul.ts', 'unknown.bin']) {
      await expect(readFilePreviewMeta(rootDir, bad, [guardedDir])).rejects.toMatchObject({ status: 415 });
    }
  });

  it('caps inline HTML at 512 KiB (413) and truncates oversized code files safely on UTF-8 boundaries', async () => {
    await expect(readFilePreviewMeta(rootDir, 'huge.html', [guardedDir])).rejects.toMatchObject({ status: 413 });

    const codeMeta = await readFilePreviewMeta(rootDir, 'huge.ts', [guardedDir]);
    expect(codeMeta.kind).toBe('code');
    expect(codeMeta.truncated).toBe(true);
    expect(codeMeta.text).toBeDefined();
    expect(codeMeta.text!.includes('\uFFFD')).toBe(false);
    expect(codeMeta.text!.length).toBe(MAX_TEXT_PREVIEW_BYTES - 1);
  });

  it('refuses raw HTTP serving of HTML, SVG, Mermaid, and code previews with 415', async () => {
    for (const file of ['widget.html', 'icon.svg', 'arch.mmd', 'app.ts']) {
      const res = await fetch(`${baseUrl}/?path=${encodeURIComponent(file)}`);
      expect(res.status).toBe(415);
    }
  });

  it('streams verified binary media with hardened security headers and full HTTP Range support', async () => {
    // Full PNG response.
    const pngRes = await fetch(`${baseUrl}/?path=assets/shot.png`);
    expect(pngRes.status).toBe(200);
    expect(pngRes.headers.get('content-type')).toBe('image/png');
    expect(pngRes.headers.get('x-content-type-options')).toBe('nosniff');
    expect(pngRes.headers.get('cache-control')).toBe('private, no-store');
    expect(pngRes.headers.get('accept-ranges')).toBe('bytes');
    expect(pngRes.headers.get('content-security-policy')).toBe("default-src 'none'; sandbox; frame-ancestors 'self'");
    expect(Buffer.from(await pngRes.arrayBuffer())).toEqual(PNG_BYTES);

    // PDF enforces sandbox + frame-ancestors 'none' + attachment download (never framed unsandboxed).
    const pdfRes = await fetch(`${baseUrl}/?path=assets/spec.pdf`);
    expect(pdfRes.status).toBe(200);
    expect(pdfRes.headers.get('content-type')).toBe('application/pdf');
    expect(pdfRes.headers.get('content-security-policy')).toBe("default-src 'none'; sandbox; frame-ancestors 'none'");
    expect(pdfRes.headers.get('content-disposition')).toContain('attachment');
    expect(Buffer.from(await pdfRes.arrayBuffer())).toEqual(PDF_BYTES);

    // Unicode PDF filenames must succeed with ASCII fallback + RFC 5987 filename* (no ERR_INVALID_CHAR 500).
    writeFileSync(join(rootDir, 'assets', '報告.pdf'), PDF_BYTES);
    const uniPdf = await fetch(`${baseUrl}/?path=${encodeURIComponent('assets/報告.pdf')}`);
    expect(uniPdf.status).toBe(200);
    expect(uniPdf.headers.get('content-disposition')).toContain('filename*=UTF-8\'\'%E5%A0%B1%E5%91%8A.pdf');
    expect(Buffer.from(await uniPdf.arrayBuffer())).toEqual(PDF_BYTES);

    // HEAD request returns headers with empty body.
    const headRes = await fetch(`${baseUrl}/?path=assets/clip.mp4`, { method: 'HEAD' });
    expect(headRes.status).toBe(200);
    expect(headRes.headers.get('content-length')).toBe(String(MP4_BYTES.length));
    expect((await headRes.arrayBuffer()).byteLength).toBe(0);

    // Partial byte range: bytes=0-9.
    const r1 = await fetch(`${baseUrl}/?path=assets/clip.mp4`, { headers: { Range: 'bytes=0-9' } });
    expect(r1.status).toBe(206);
    expect(r1.headers.get('content-range')).toBe(`bytes 0-9/${MP4_BYTES.length}`);
    expect(r1.headers.get('content-length')).toBe('10');
    expect(Buffer.from(await r1.arrayBuffer())).toEqual(MP4_BYTES.subarray(0, 10));

    // Open-ended range: bytes=24-.
    const r2 = await fetch(`${baseUrl}/?path=assets/clip.mp4`, { headers: { Range: 'bytes=24-' } });
    expect(r2.status).toBe(206);
    expect(r2.headers.get('content-range')).toBe(`bytes 24-${MP4_BYTES.length - 1}/${MP4_BYTES.length}`);
    expect(Buffer.from(await r2.arrayBuffer())).toEqual(MP4_BYTES.subarray(24));

    // Suffix range: bytes=-10.
    const r3 = await fetch(`${baseUrl}/?path=assets/clip.mp4`, { headers: { Range: 'bytes=-10' } });
    expect(r3.status).toBe(206);
    expect(r3.headers.get('content-range')).toBe(`bytes ${MP4_BYTES.length - 10}-${MP4_BYTES.length - 1}/${MP4_BYTES.length}`);
    expect(Buffer.from(await r3.arrayBuffer())).toEqual(MP4_BYTES.subarray(MP4_BYTES.length - 10));

    // Invalid / unsatisfiable ranges return 416 with Content-Range: bytes */<size>.
    for (const badRange of ['bytes=9999-', 'bytes=10-5', 'bytes=0-1, 2-3', 'items=0-5']) {
      const rBad = await fetch(`${baseUrl}/?path=assets/clip.mp4`, { headers: { Range: badRange } });
      expect(rBad.status).toBe(416);
      expect(rBad.headers.get('content-range')).toBe(`bytes */${MP4_BYTES.length}`);
    }
  });

  it('unconditionally blocks provider credentials and secrets even when guardedDirs is empty', async () => {
    mkdirSync(join(rootDir, '.codex'), { recursive: true });
    mkdirSync(join(rootDir, '.claude'), { recursive: true });
    mkdirSync(join(rootDir, '.gemini'), { recursive: true });
    writeFileSync(join(rootDir, '.codex', 'auth.json'), '{"token":"secret"}');
    writeFileSync(join(rootDir, '.claude', 'credentials.json'), '{"token":"secret"}');
    writeFileSync(join(rootDir, '.gemini', 'oauth_creds.json'), '{"token":"secret"}');
    writeFileSync(join(rootDir, '.env'), 'API_KEY=secret');
    writeFileSync(join(rootDir, '.env.example'), 'API_KEY=placeholder');
    writeFileSync(join(rootDir, 'private.pem'), '-----BEGIN PRIVATE KEY-----');

    for (const blocked of [
      '.codex/auth.json',
      '.claude/credentials.json',
      '.gemini/oauth_creds.json',
      '.env',
      'private.pem',
    ]) {
      await expect(readFilePreviewMeta(rootDir, blocked, [])).rejects.toMatchObject({ status: 403 });
    }
    // Normal workspace JSON stays readable as code.
    writeFileSync(join(rootDir, 'config.json'), '{"ok":true}');
    const ok = await readFilePreviewMeta(rootDir, 'config.json', []);
    expect(ok.kind).toBe('code');

    // Blocks workspace roots whose own ancestor path contains a credential directory (e.g. /custom/.codex).
    const customCodexDir = join(rootDir, 'custom', '.codex');
    mkdirSync(customCodexDir, { recursive: true });
    writeFileSync(join(customCodexDir, 'auth.json'), '{"token":"secret"}');
    await expect(readFilePreviewMeta(customCodexDir, 'auth.json', [])).rejects.toMatchObject({ status: 403 });

    // Blocks custom env-configured provider roots (CODEX_HOME) even when path has no dot-segment.
    const envCodexDir = join(rootDir, 'custom-codex-home');
    mkdirSync(envCodexDir, { recursive: true });
    writeFileSync(join(envCodexDir, 'auth.json'), '{"token":"secret"}');
    const prevCodexHome = process.env.CODEX_HOME;
    process.env.CODEX_HOME = envCodexDir;
    try {
      await expect(readFilePreviewMeta(envCodexDir, 'auth.json', [])).rejects.toMatchObject({ status: 403 });
    } finally {
      if (prevCodexHome === undefined) delete process.env.CODEX_HOME;
      else process.env.CODEX_HOME = prevCodexHome;
    }

    // Hardlinked files (nlink > 1) are rejected so workspace files hardlinked to credentials cannot leak.
    const outsideSecret = join(outsideDir, 'secret-cred.json');
    writeFileSync(outsideSecret, '{"token":"hardlink-secret"}');
    const hardlinkPath = join(rootDir, 'hardlinked.json');
    linkSync(outsideSecret, hardlinkPath);
    await expect(readFilePreviewMeta(rootDir, 'hardlinked.json', [])).rejects.toMatchObject({ status: 403 });

    // Allows normal worktree workspaces nested under `.superspace/worktrees/<id>`.
    const wtDir = join(rootDir, '.superspace', 'worktrees', 'wt123');
    mkdirSync(wtDir, { recursive: true });
    writeFileSync(join(wtDir, 'app.ts'), 'export const x = 1;\n');
    const wtMeta = await readFilePreviewMeta(wtDir, 'app.ts', []);
    expect(wtMeta.kind).toBe('code');
  });
});
