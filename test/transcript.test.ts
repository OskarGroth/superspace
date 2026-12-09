import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { appendFileSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Transcript } from '../server/transcript.ts';
import type { Entry } from '../shared/types.ts';
import { Conversation, jsonl, type Rec } from '../tools/fixtures.ts';

let dir: string;
let file: string;
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), 'ss-transcript-'));
  file = join(dir, 's.jsonl');
});
afterEach(() => rmSync(dir, { recursive: true, force: true }));

const texts = (entries: Entry[]) =>
  entries.map((e) => (e.kind === 'tool-use' ? `use:${e.name}` : e.kind === 'tool-result' ? `result:${e.text}` : 'text' in e ? `${e.kind}:${e.text}` : (e as Entry).kind));

async function loadAll(t: Transcript): Promise<Entry[]> {
  const page = await t.load();
  const all = [...page.entries];
  let cursor = page.cursor;
  while (cursor) {
    const p = await t.earlier(cursor);
    all.unshift(...p.entries);
    cursor = p.cursor;
  }
  return all;
}

describe('Transcript', () => {
  it('renders the branch in order and hides internal records', async () => {
    const c = new Conversation('s', '/w');
    const recs: Rec[] = [...c.internal(), c.user('hello'), c.attachment(), c.thinking('hmm'), c.assistantText('hi there'), ...c.title('T')];
    writeFileSync(file, jsonl(recs));
    const page = await new Transcript(file).load();
    expect(texts(page.entries)).toEqual(['user:hello', 'thinking:hmm', 'assistant:hi there']);
    expect(page.cursor).toBeUndefined();
  });

  it('includes parallel tool results that hang off the branch, once each', async () => {
    const c = new Conversation('s', '/w');
    const recs: Rec[] = [c.user('go')];
    const a = c.toolUse('Grep', { pattern: 'a' });
    const b = c.toolUse('Glob', { pattern: 'b' });
    recs.push(a, b, c.toolResult(a.toolUseId, 'A', { parent: a.uuid, advance: false }), c.toolResult(b.toolUseId, 'B'), c.assistantText('done'));
    writeFileSync(file, jsonl(recs));
    const entries = await loadAll(new Transcript(file, { pageSize: 2, chunkSize: 64 }));
    expect(texts(entries)).toEqual(['user:go', 'use:Grep', 'use:Glob', 'result:A', 'result:B', 'assistant:done']);
  });

  it('pages backward through a long transcript with small chunks', async () => {
    const c = new Conversation('s', '/w');
    const recs: Rec[] = [];
    for (let i = 0; i < 300; i++) recs.push(c.user(`q${i}`), c.assistantText(`a${i}`));
    writeFileSync(file, jsonl(recs));
    const t = new Transcript(file, { pageSize: 50, chunkSize: 1024 });
    const first = await t.load();
    expect(first.entries).toHaveLength(50);
    expect(texts(first.entries).at(-1)).toBe('assistant:a299');
    const all = await loadAll(new Transcript(file, { pageSize: 50, chunkSize: 1024 }));
    expect(all).toHaveLength(600);
    expect(texts(all)[0]).toBe('user:q0');
  });

  it('crosses a compaction boundary through logicalParentUuid', async () => {
    const c = new Conversation('s', '/w');
    const before = [c.user('old question'), c.assistantText('old answer')];
    const boundary = { type: 'system', subtype: 'compact_boundary', uuid: 'cb', parentUuid: null, logicalParentUuid: c.last, isSidechain: false };
    c.last = 'cb';
    const summary = { ...c.user('Summary of the conversation'), isCompactSummary: true };
    writeFileSync(file, jsonl([...before, boundary, summary, c.user('new question')]));
    const entries = await loadAll(new Transcript(file));
    expect(texts(entries)).toEqual(['user:old question', 'assistant:old answer', 'notice:Conversation compacted', 'compact-summary:Summary of the conversation', 'user:new question']);
  });

  it('appends new lines and ignores a line still being written', async () => {
    const c = new Conversation('s', '/w');
    writeFileSync(file, jsonl([c.user('one')]));
    const t = new Transcript(file);
    await t.load();
    expect(await t.poll()).toBeUndefined();

    const reply = JSON.stringify(c.assistantText('two'));
    appendFileSync(file, reply.slice(0, 20));
    expect(await t.poll()).toBeUndefined();
    appendFileSync(file, reply.slice(20) + '\n');
    const ev = await t.poll();
    expect(ev?.type).toBe('append');
    expect(ev?.type === 'append' && texts(ev.entries)).toEqual(['assistant:two']);
  });

  it('appends a parallel result that arrives after the next call', async () => {
    const c = new Conversation('s', '/w');
    writeFileSync(file, jsonl([c.user('go')]));
    const t = new Transcript(file);
    await t.load();
    const a = c.toolUse('Read', { file_path: '/w/a' });
    const b = c.toolUse('Read', { file_path: '/w/b' });
    appendFileSync(file, jsonl([a, b]));
    expect(texts(((await t.poll()) as any).entries)).toEqual(['use:Read', 'use:Read']);
    appendFileSync(file, jsonl([c.toolResult(a.toolUseId, 'A', { parent: a.uuid, advance: false })]));
    const ev = await t.poll();
    expect(ev?.type).toBe('append');
    appendFileSync(file, jsonl([c.toolResult(b.toolUseId, 'B'), c.assistantText('ok')]));
    const ev2 = await t.poll();
    expect(ev2?.type === 'append' && texts(ev2.entries)).toEqual(['result:B', 'assistant:ok']);
  });

  it('switches to the new branch after a rewind', async () => {
    const c = new Conversation('s', '/w');
    const q1 = c.user('first');
    const recs = [q1, c.assistantText('answer one'), c.user('abandoned'), c.assistantText('abandoned answer')];
    writeFileSync(file, jsonl(recs));
    const t = new Transcript(file);
    await t.load();
    c.last = recs[1].uuid as string;
    appendFileSync(file, jsonl([c.user('retry'), c.assistantText('better')]));
    const ev = await t.poll();
    expect(ev?.type).toBe('reset');
    expect(ev?.type === 'reset' && texts(ev.entries)).toEqual(['user:first', 'assistant:answer one', 'user:retry', 'assistant:better']);
    // A fresh load picks the same branch.
    expect(texts((await new Transcript(file).load()).entries)).toEqual(['user:first', 'assistant:answer one', 'user:retry', 'assistant:better']);
  });

  it('reads subagent transcripts, whose records are all sidechain records', async () => {
    const c = new Conversation('s', '/w');
    const recs = [c.user('task'), c.assistantText('report')].map((r) => ({ ...r, isSidechain: true }));
    writeFileSync(file, jsonl(recs));
    expect(texts((await new Transcript(file).load()).entries)).toEqual([]);
    expect(texts((await new Transcript(file, { sidechain: true }).load()).entries)).toEqual(['user:task', 'assistant:report']);
  });

  it('appends through records that are not messages', async () => {
    const c = new Conversation('s', '/w');
    writeFileSync(file, jsonl([c.user('U1'), c.assistantText('A1'), c.attachment()]));
    const t = new Transcript(file);
    await t.load();
    appendFileSync(file, jsonl([c.user('U2')]));
    const ev = await t.poll();
    expect(ev?.type === 'append' && texts(ev.entries)).toEqual(['user:U2']);

    // A non-message record off the tip that the next message does not descend from.
    const a2 = c.assistantText('A2');
    appendFileSync(file, jsonl([a2, { ...c.attachment(), parentUuid: a2.uuid }]));
    await t.poll();
    c.last = a2.uuid;
    appendFileSync(file, jsonl([c.user('U3')]));
    const ev2 = await t.poll();
    expect(ev2?.type === 'append' && texts(ev2.entries)).toEqual(['user:U3']);
  });

  it('appends a parallel result reached through an attachment', async () => {
    const c = new Conversation('s', '/w');
    writeFileSync(file, jsonl([c.user('go')]));
    const t = new Transcript(file);
    await t.load();
    const a = c.toolUse('Read', { file_path: '/w/a' });
    const b = c.toolUse('Read', { file_path: '/w/b' });
    appendFileSync(file, jsonl([a, b]));
    await t.poll();
    const att = { ...c.attachment(), parentUuid: a.uuid };
    appendFileSync(file, jsonl([att, c.toolResult(a.toolUseId, 'A', { parent: att.uuid, advance: false })]));
    const ev = await t.poll();
    expect(ev?.type === 'append' && texts(ev.entries)).toEqual(['result:A']);
  });

  it('refuses a cursor from before a reset', async () => {
    const c = new Conversation('s', '/w');
    const recs: Rec[] = [];
    for (let i = 0; i < 10; i++) recs.push(c.user(`q${i}`));
    writeFileSync(file, jsonl(recs));
    const t = new Transcript(file, { pageSize: 3 });
    const page = await t.load();
    expect(page.cursor).toBeDefined();
    c.last = recs[2].uuid as string;
    appendFileSync(file, jsonl([c.user('branch')]));
    expect((await t.poll())?.type).toBe('reset');
    expect((await t.earlier(page.cursor!)).entries).toEqual([]);
  });

  it('treats a parent missing from the file as the start', async () => {
    const c = new Conversation('s', '/w');
    c.last = 'not-in-file';
    writeFileSync(file, jsonl([c.user('orphan'), c.assistantText('reply')]));
    const page = await new Transcript(file).load();
    expect(texts(page.entries)).toEqual(['user:orphan', 'assistant:reply']);
    expect(page.cursor).toBeUndefined();
  });

  it('handles a line longer than the read chunk', async () => {
    const c = new Conversation('s', '/w');
    const big = 'x'.repeat(10_000);
    writeFileSync(file, jsonl([c.user('q'), c.assistantText(big), c.user('after')]));
    const entries = await loadAll(new Transcript(file, { chunkSize: 256 }));
    expect(entries.map((e) => e.kind)).toEqual(['user', 'assistant', 'user']);
  });

  it('reloads when the file is replaced by a shorter one', async () => {
    const c = new Conversation('s', '/w');
    writeFileSync(file, jsonl([c.user('a'), c.assistantText('b'), c.user('c')]));
    const t = new Transcript(file);
    await t.load();
    const d = new Conversation('s', '/w');
    writeFileSync(file, jsonl([d.user('z')]));
    const ev = await t.poll();
    expect(ev?.type === 'reset' && texts(ev.entries)).toEqual(['user:z']);
  });
});
