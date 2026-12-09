// The host's own log when it runs as a service: what it prints goes to a file that starts
// afresh at about 8 MB, keeping a few previous ones, so it never needs system log config.

import { appendFileSync, renameSync, rmSync, statSync } from 'node:fs';
import { format } from 'node:util';

export const LOG_ROTATE_BYTES = 8 * 1024 * 1024;
const KEEP = 3;

/** Rotates <file> → <file>.1 → … → <file>.KEEP when it has grown past `max`. */
export function rotate(file: string, max = LOG_ROTATE_BYTES, keep = KEEP): void {
  let size = 0;
  try {
    size = statSync(file).size;
  } catch {
    return;
  }
  if (size < max) return;
  rmSync(`${file}.${keep}`, { force: true });
  for (let i = keep - 1; i >= 1; i--) {
    try {
      renameSync(`${file}.${i}`, `${file}.${i + 1}`);
    } catch {
      // That generation doesn't exist yet.
    }
  }
  renameSync(file, `${file}.1`);
}

/** Sends console output to `file`, with a timestamp per line and rotation. */
export function logTo(file: string, max = LOG_ROTATE_BYTES): void {
  let written = 0;
  try {
    written = statSync(file).size;
  } catch {
    // A new file.
  }
  const write = (level: string, args: unknown[]) => {
    const line = `${new Date().toISOString()} ${level} ${format(...args)}\n`;
    try {
      const bytes = Buffer.byteLength(line);
      if (written + bytes > max) {
        rotate(file, 0);
        written = 0;
      }
      appendFileSync(file, line);
      written += bytes;
    } catch {
      // Logging must never take the host down.
    }
  };
  console.log = (...args: unknown[]) => write('info', args);
  console.info = console.log;
  console.warn = (...args: unknown[]) => write('warn', args);
  console.error = (...args: unknown[]) => write('error', args);
  console.debug = (...args: unknown[]) => write('debug', args);
  console.trace = (...args: unknown[]) => write('trace', args);
}
