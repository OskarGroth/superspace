// One image from a transcript, by where it sits: "<record uuid>.<block>" for an image Oskar
// sent, "<record uuid>.<block>.<inner block>" for one in a tool result. Read-only.
//
// Each transcript is scanned once (and then only what was appended) for the records that
// hold images; a thumbnail then reads just its own record.

import { open } from 'node:fs/promises';

export const IMAGE_KEY = /^([0-9a-f-]{36})\.(\d{1,4})(?:\.(\d{1,4}))?$/;
const TYPES = new Set(['image/png', 'image/jpeg', 'image/gif', 'image/webp']);
const IMAGE = Buffer.from('"type":"image"');
const CHUNK = 4 * 1024 * 1024;

interface Index {
  /** Bytes scanned so far: the end of the last complete line. */
  scanned: number;
  /** Record uuid → where its line is. */
  at: Map<string, { start: number; length: number }>;
}
const indexes = new Map<string, Index>();

/** Scans `path` from `index.scanned` to its end, recording image-holding records. */
async function scan(path: string, index: Index): Promise<void> {
  const fh = await open(path, 'r');
  try {
    let pending: Buffer[] = [];
    let lineStart = index.scanned;
    let pos = index.scanned;
    const buf = Buffer.alloc(CHUNK);
    for (;;) {
      const { bytesRead } = await fh.read(buf, 0, CHUNK, pos);
      if (!bytesRead) break;
      const chunk = buf.subarray(0, bytesRead);
      let from = 0;
      let nl: number;
      while ((nl = chunk.indexOf(10, from)) >= 0) {
        const line = pending.length ? Buffer.concat([...pending, chunk.subarray(from, nl)]) : chunk.subarray(from, nl);
        pending = [];
        if (line.includes(IMAGE)) {
          try {
            const uuid = JSON.parse(line.toString('utf8'))?.uuid;
            if (typeof uuid === 'string') index.at.set(uuid, { start: lineStart, length: line.length });
          } catch {
            // Not a complete record.
          }
        }
        lineStart = pos + nl + 1;
        from = nl + 1;
      }
      if (from < chunk.length) pending.push(Buffer.from(chunk.subarray(from)));
      pos += bytesRead;
    }
    index.scanned = lineStart;
  } finally {
    await fh.close();
  }
}

export async function imageFrom(transcript: string, key: string): Promise<{ type: string; data: Buffer } | undefined> {
  const m = IMAGE_KEY.exec(key);
  if (!m) return undefined;
  const [, uuid, i, j] = m;
  const fh = await open(transcript, 'r');
  let rec: any;
  try {
    const { size } = await fh.stat();
    let index = indexes.get(transcript);
    // A transcript that shrank was rewritten: start over.
    if (!index || size < index.scanned) indexes.set(transcript, (index = { scanned: 0, at: new Map() }));
    if (!index.at.has(uuid) && size > index.scanned) await scan(transcript, index);
    const at = index.at.get(uuid);
    if (!at) return undefined;
    const line = Buffer.alloc(at.length);
    await fh.read(line, 0, at.length, at.start);
    rec = JSON.parse(line.toString('utf8'));
  } catch {
    return undefined;
  } finally {
    await fh.close();
  }
  if (rec?.uuid !== uuid) return undefined;
  let block = rec.message?.content?.[Number(i)];
  if (j !== undefined) block = Array.isArray(block?.content) ? block.content[Number(j)] : undefined;
  const src = block?.type === 'image' ? block.source : undefined;
  if (src?.type !== 'base64' || !TYPES.has(src.media_type) || typeof src.data !== 'string') return undefined;
  return { type: src.media_type, data: Buffer.from(src.data, 'base64') };
}
