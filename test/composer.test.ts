// What the composer sends besides text: attachments, and the paths offered for @-mentions.

import { afterAll, describe, expect, it } from 'vitest';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { attachmentsOf, messageContent } from '../server/attachments.ts';
import { findFiles } from '../server/files.ts';
import { lines } from '../server/runner.ts';
import { toEntries } from '../server/entries.ts';

const b64 = (s: string | Buffer) => Buffer.from(s).toString('base64');
const dirs: string[] = [];
afterAll(() => dirs.forEach((d) => rmSync(d, { recursive: true, force: true })));

describe('attachments', () => {
  it('sends images and PDFs as blocks and text files as text, before the message', () => {
    const content = messageContent('What is this?', [
      { name: 'shot.png', type: 'image/png', data: b64('png') },
      { name: 'spec.pdf', type: 'application/pdf', data: b64('%PDF') },
      { name: 'notes.md', type: 'text/markdown', data: b64('# Notes') },
    ]) as any[];
    expect(content.map((b) => b.type)).toEqual(['image', 'document', 'text', 'text']);
    expect(content[0].source).toEqual({ type: 'base64', media_type: 'image/png', data: b64('png') });
    expect(content[1]).toMatchObject({ title: 'spec.pdf', source: { media_type: 'application/pdf' } });
    expect(content[2].text).toBe('Attached file notes.md:\n\n# Notes');
    expect(content[3]).toEqual({ type: 'text', text: 'What is this?' });
    expect(messageContent('just text', [])).toBe('just text');
  });

  it('refuses what Claude can’t take', () => {
    expect(() => messageContent('', [{ name: 'a.zip', type: 'application/zip', data: b64('PK') }])).toThrow(/only images, PDFs and text/);
    expect(() => messageContent('', [{ name: 'big.png', type: 'image/png', data: b64(Buffer.alloc(6 * 1024 * 1024)) }])).toThrow(/larger than 5 MB/);
    expect(() => messageContent('', [{ name: 'bin.txt', type: 'text/plain', data: b64(Buffer.from([0, 1, 2])) }])).toThrow(/not a text file/);
    expect(() => attachmentsOf([{ name: 'x', type: 'image/png', data: 'not base64!' }])).toThrow(/Invalid attachment/);
    expect(() => attachmentsOf(Array.from({ length: 11 }, () => ({ name: 'x', type: 'text/plain', data: '' })))).toThrow(/At most 10/);
    expect(() => attachmentsOf([{ name: 'x', type: 'image/png', data: 'abc' }])).toThrow(/Invalid attachment/);
    expect(attachmentsOf(undefined)).toEqual([]);
  });

  it('shows attached files by name in the transcript, not their contents', () => {
    const [entry] = toEntries({
      type: 'user',
      uuid: 'u1',
      message: {
        role: 'user',
        content: [
          { type: 'image', source: { type: 'base64', media_type: 'image/png', data: 'cG5n' } },
          { type: 'document', title: 'spec.pdf', source: { type: 'base64', media_type: 'application/pdf', data: 'JVBERg==' } },
          { type: 'text', text: 'Attached file notes.md:\n\n# Long notes' },
          { type: 'text', text: 'Please read these' },
        ],
      },
    } as any);
    expect(entry).toMatchObject({ kind: 'user', text: 'Please read these', images: 1, files: ['spec.pdf', 'notes.md'] });
  });
});

describe('runner line reader', () => {
  it('splits lines across chunks, and a long line in many chunks stays fast', () => {
    const got: string[] = [];
    const feed = lines((l) => got.push(l));
    feed('a\nb');
    feed('c\n\nd');
    expect(got).toEqual(['a', 'bc', '']);
    const long = 'x'.repeat(16 * 1024 * 1024);
    const started = Date.now();
    for (let i = 0; i < long.length; i += 8192) feed(long.slice(i, i + 8192));
    feed('\n');
    expect(got.at(-1)).toHaveLength(long.length + 1); // 'd' + the long line
    expect(Date.now() - started).toBeLessThan(2000);
  });
});

describe('files for @-mentions', () => {
  it('lists a git folder’s files without ignored ones, names first', async () => {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), 'ss-files-')));
    dirs.push(dir);
    execFileSync('git', ['init', '-q'], { cwd: dir });
    mkdirSync(join(dir, 'src'));
    mkdirSync(join(dir, 'build'));
    writeFileSync(join(dir, 'src', 'app.ts'), '');
    writeFileSync(join(dir, 'src', 'mapper.ts'), '');
    writeFileSync(join(dir, 'build', 'app.js'), '');
    writeFileSync(join(dir, '.gitignore'), 'build/\n');
    expect(await findFiles(dir, 'app')).toEqual(['src/app.ts', 'src/mapper.ts']);
    expect(await findFiles(dir, 'zzz')).toEqual([]);
  });

  it('keeps non-ASCII names as they are', async () => {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), 'ss-files-')));
    dirs.push(dir);
    execFileSync('git', ['init', '-q'], { cwd: dir });
    writeFileSync(join(dir, 'räksmörgås.md'), '');
    writeFileSync(join(dir, 'my notes.txt'), '');
    expect((await findFiles(dir, '')).sort()).toEqual(['my notes.txt', 'räksmörgås.md']);
  });

  it('walks a folder outside git, skipping dependencies', async () => {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), 'ss-files-')));
    dirs.push(dir);
    mkdirSync(join(dir, 'node_modules', 'x'), { recursive: true });
    writeFileSync(join(dir, 'node_modules', 'x', 'index.js'), '');
    writeFileSync(join(dir, 'index.js'), '');
    expect(await findFiles(dir, 'index')).toEqual(['index.js']);
  });
});
