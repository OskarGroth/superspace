// Files Oskar attaches to a message: images and PDFs go to Claude as content blocks,
// text files as text. Nothing is written to disk; limits keep a message within what the
// Claude API accepts.

import type { Attachment } from '../shared/types.ts';
import { DriveError } from './driver.ts';

const IMAGE_TYPES = new Set(['image/png', 'image/jpeg', 'image/gif', 'image/webp']);
export const MAX_ATTACHMENTS = 10;
const MAX_IMAGE = 5 * 1024 * 1024;
const MAX_PDF = 20 * 1024 * 1024;
const MAX_TEXT = 512 * 1024;
const MAX_TOTAL = 24 * 1024 * 1024;

/** Sanitizes an attachment filename to a non-empty single-line label (no control chars or newlines). */
export function sanitizeAttachmentName(name: string): string {
  let out = '';
  for (let i = 0; i < name.length; i++) {
    const c = name.charCodeAt(i);
    out += c < 0x20 || c === 0x7f ? ' ' : name[i];
  }
  const clean = out.replace(/\s+/g, ' ').trim().slice(0, 200);
  return clean || 'attachment';
}

/**
 * Recognizes a serialized text-attachment block (`Attached file <name>:\n\n...`) and returns its
 * sanitized filename. Handles both current single-line names and legacy pre-fix names (up to 200
 * chars) that may contain embedded newlines.
 */
export function attachedFileName(text: string): string | undefined {
  if (!text.startsWith('Attached file ')) return undefined;
  const sep = text.indexOf(':\n\n');
  if (sep < 0 || sep > 14 + 200) return undefined;
  return sanitizeAttachmentName(text.slice(14, sep));
}

/** Checks attachments from a request body; throws a DriveError saying what's wrong. */
export function attachmentsOf(value: unknown): Attachment[] {
  if (value === undefined) return [];
  if (!Array.isArray(value)) throw new DriveError(400, 'Invalid attachments');
  if (value.length > MAX_ATTACHMENTS) throw new DriveError(413, `At most ${MAX_ATTACHMENTS} attachments per message`);
  return value.map((a) => {
    if (typeof a?.name !== 'string' || typeof a?.type !== 'string' || typeof a?.data !== 'string' || !/^[A-Za-z0-9+/]*={0,2}$/.test(a.data) || a.data.length % 4 !== 0) throw new DriveError(400, 'Invalid attachment');
    return { name: sanitizeAttachmentName(a.name), type: a.type.toLowerCase(), data: a.data };
  });
}

const size = (a: Attachment) => Math.floor((a.data.length * 3) / 4);

/** Whether an attachment of this type and name can be sent as text. */
export function isText(type: string, name: string): boolean {
  return type.startsWith('text/') || /^application\/(json|xml|x-yaml|yaml|javascript|typescript|x-sh|toml)$/.test(type) || (!type && /\.[\w]{1,8}$/.test(name));
}

/** The message Claude gets: attachments first, then the text. */
export function messageContent(text: string, attachments: Attachment[]): string | unknown[] {
  if (!attachments.length) return text;
  let total = 0;
  const blocks: unknown[] = [];
  for (const a of attachments) {
    const name = sanitizeAttachmentName(a.name);
    const bytes = size(a);
    total += bytes;
    if (total > MAX_TOTAL) throw new DriveError(413, 'The attachments are too large together');
    if (IMAGE_TYPES.has(a.type)) {
      if (bytes > MAX_IMAGE) throw new DriveError(413, `${name} is larger than 5 MB`);
      blocks.push({ type: 'image', source: { type: 'base64', media_type: a.type, data: a.data } });
    } else if (a.type === 'application/pdf') {
      if (bytes > MAX_PDF) throw new DriveError(413, `${name} is larger than 20 MB`);
      blocks.push({ type: 'document', source: { type: 'base64', media_type: 'application/pdf', data: a.data }, title: name });
    } else if (isText(a.type, name)) {
      if (bytes > MAX_TEXT) throw new DriveError(413, `${name} is larger than 512 KB`);
      const content = Buffer.from(a.data, 'base64').toString('utf8');
      if (content.includes('\u0000')) throw new DriveError(415, `${name} is not a text file`);
      blocks.push({ type: 'text', text: `Attached file ${name}:\n\n${content}` });
    } else {
      throw new DriveError(415, `${name}: only images, PDFs and text files can be attached`);
    }
  }
  if (text.trim()) blocks.push({ type: 'text', text });
  return blocks;
}
