// Read-only SwiftUI `#Preview` / `PreviewProvider` workspace scanner and
// explicit human-only Apple Simulator (`xcrun simctl`) controller.
//
// Security invariants (AGENTS.md):
// - Purely read-only when scanning workspaces (strictly inside session root, skips symlinks escaping root).
// - Never compiles or executes untrusted Swift code on the host.
// - Simulator mutations (`boot`, `open`, `appearance`, `screenshot`) are strictly authenticated human HTTP actions.

import { execFile } from 'node:child_process';
import { existsSync, realpathSync } from 'node:fs';
import { lstat, readdir, readFile, rm } from 'node:fs/promises';
import { basename, dirname, join, relative, sep } from 'node:path';
import { tmpdir } from 'node:os';
import { randomUUID } from 'node:crypto';
import { promisify } from 'node:util';
import type { SimulatorDeviceItem, SwiftUIPlatform, SwiftUIProjectPreviewItem } from '../shared/types.ts';

const execFileAsync = promisify(execFile);

const SKIP_DIRS = new Set([
  '.git',
  '.build',
  '.swiftpm',
  'DerivedData',
  'node_modules',
  'Pods',
  'Carthage',
  'dist',
  'build',
  '.next',
  '.turbo',
]);

const MAX_SCAN_FILES = 600;
const MAX_SCAN_DEPTH = 9;
const MAX_FILE_BYTES = 256 * 1024;
const SIM_UDID_RE = /^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$/;

function isInsideRoot(rootReal: string, candidateReal: string): boolean {
  return candidateReal === rootReal || candidateReal.startsWith(rootReal + sep);
}

/** Finds nearest enclosing `Package.swift` (with SwiftPM module name if under `Sources/<Module>`) or `.xcodeproj`/`.xcworkspace`. */
async function detectSwiftContext(
  rootReal: string,
  fileReal: string,
  xcodeCache: Map<string, string | null>,
): Promise<{ packageRoot?: string; moduleName?: string; xcodeProject?: string }> {
  let dir = dirname(fileReal);
  let packageRoot: string | undefined;
  let xcodeProject: string | undefined;

  while (isInsideRoot(rootReal, dir)) {
    if (!packageRoot && existsSync(join(dir, 'Package.swift'))) {
      packageRoot = dir;
    }
    if (!xcodeProject) {
      let cached = xcodeCache.get(dir);
      if (cached === undefined) {
        try {
          const entries = await readdir(dir);
          const found = entries.find((e) => e.endsWith('.xcworkspace')) ?? entries.find((e) => e.endsWith('.xcodeproj'));
          cached = found ? join(dir, found) : null;
        } catch {
          cached = null;
        }
        xcodeCache.set(dir, cached);
      }
      if (cached) xcodeProject = cached;
    }
    if (packageRoot && xcodeProject) break;
    const parent = dirname(dir);
    if (parent === dir) break;
    dir = parent;
  }

  let moduleName: string | undefined;
  if (packageRoot) {
    const rel = relative(packageRoot, fileReal).split(sep);
    if (rel[0] === 'Sources' && rel.length >= 3 && rel[1]) {
      moduleName = rel[1];
    }
  }

  return { packageRoot, moduleName, xcodeProject };
}

function inferPlatformHint(source: string): SwiftUIPlatform {
  if (/\bimport\s+UIKit\b/.test(source) || /\bUIColor\b|\bUIApplication\b|\bUIScreen\b/.test(source)) {
    return 'ios';
  }
  if (/\bimport\s+AppKit\b|\bNSColor\b|\bNSWindow\b/.test(source)) {
    return 'macos';
  }
  if (/\bnavigationBarTitleDisplayMode\b|\btoolbarRole\b|\b\.navigationBarTrailing\b/.test(source)) {
    return 'ios';
  }
  return 'macos';
}

/**
 * Replaces Swift line comments and nested block comments with spaces while preserving
 * line breaks and single-line string literals (needed to capture `#Preview("Title")`).
 * Multiline string literals (`"""..."""`) are blanked out so code inside strings never matches.
 */
function maskSwiftCommentsAndMultilineStrings(source: string): string {
  const out: string[] = [];
  const n = source.length;
  let i = 0;
  let blockCommentDepth = 0;
  let inLineComment = false;
  let inSingleString = false;
  let inMultiString = false;

  while (i < n) {
    const ch = source[i]!;
    const next = i + 1 < n ? source[i + 1]! : '';
    const next2 = i + 2 < n ? source[i + 2]! : '';

    if (inLineComment) {
      if (ch === '\n') {
        inLineComment = false;
        out.push('\n');
      } else {
        out.push(' ');
      }
      i += 1;
      continue;
    }

    if (blockCommentDepth > 0) {
      if (ch === '/' && next === '*') {
        blockCommentDepth += 1;
        out.push(' ', ' ');
        i += 2;
      } else if (ch === '*' && next === '/') {
        blockCommentDepth -= 1;
        out.push(' ', ' ');
        i += 2;
      } else {
        out.push(ch === '\n' ? '\n' : ' ');
        i += 1;
      }
      continue;
    }

    if (inMultiString) {
      if (ch === '\\' && next) {
        out.push(' ', next === '\n' ? '\n' : ' ');
        i += 2;
      } else if (ch === '"' && next === '"' && next2 === '"') {
        inMultiString = false;
        out.push(' ', ' ', ' ');
        i += 3;
      } else {
        out.push(ch === '\n' ? '\n' : ' ');
        i += 1;
      }
      continue;
    }

    if (inSingleString) {
      out.push(ch);
      if (ch === '\\' && next) {
        out.push(next);
        i += 2;
      } else {
        if (ch === '"' || ch === '\n') inSingleString = false;
        i += 1;
      }
      continue;
    }

    if (ch === '/' && next === '/') {
      inLineComment = true;
      out.push(' ', ' ');
      i += 2;
      continue;
    }
    if (ch === '/' && next === '*') {
      blockCommentDepth = 1;
      out.push(' ', ' ');
      i += 2;
      continue;
    }
    if (ch === '"' && next === '"' && next2 === '"') {
      inMultiString = true;
      out.push(' ', ' ', ' ');
      i += 3;
      continue;
    }
    if (ch === '"') {
      inSingleString = true;
      out.push(ch);
      i += 1;
      continue;
    }

    out.push(ch);
    i += 1;
  }
  return out.join('');
}

/** Extracts `#Preview(...) { ... }` and `PreviewProvider` declarations from a Swift source file. */
export function parseSwiftUIPreviewsInSource(source: string): Array<{
  title: string;
  line: number;
  previewIndex: number;
  kind: 'macro' | 'provider';
  declarationName?: string;
}> {
  const masked = maskSwiftCommentsAndMultilineStrings(source);
  if (!/\bimport\s+SwiftUI\b/.test(masked)) return [];
  const results: Array<{
    title: string;
    line: number;
    previewIndex: number;
    kind: 'macro' | 'provider';
    declarationName?: string;
  }> = [];
  const lines = masked.split('\n');
  let macroIndex = 0;
  let providerIndex = 0;

  for (let i = 0; i < lines.length; i++) {
    const trimmed = lines[i]!.trim();
    if (!trimmed) continue;

    // Match `#Preview` or `#Preview("Custom Name")` or `#Preview("Name", traits: ...)`
    const macroMatch = trimmed.match(/^#Preview(?:\s*\(\s*"([^"\n]{1,80})")?/);
    if (macroMatch) {
      const label = macroMatch[1]?.trim();
      results.push({
        title: label && label.length > 0 ? label : macroIndex === 0 ? 'Preview' : `Preview ${macroIndex + 1}`,
        line: i + 1,
        previewIndex: macroIndex,
        kind: 'macro',
      });
      macroIndex += 1;
      continue;
    }

    // Match `struct Foo_Previews: PreviewProvider`
    const providerMatch = trimmed.match(/^(?:public\s+|internal\s+|private\s+|fileprivate\s+)?struct\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*[^{]*\bPreviewProvider\b/);
    if (providerMatch) {
      const structName = providerMatch[1]!;
      const rawName = structName.replace(/_?Previews?$/, '') || structName;
      results.push({
        title: rawName,
        line: i + 1,
        previewIndex: providerIndex,
        kind: 'provider',
        declarationName: structName,
      });
      providerIndex += 1;
    }
  }

  return results;
}

/** Scans a session working directory for SwiftUI `#Preview` blocks and `PreviewProvider` declarations. */
export async function scanSwiftUIPreviews(rootDir: string): Promise<SwiftUIProjectPreviewItem[]> {
  if (!rootDir || !existsSync(rootDir)) return [];
  let rootReal: string;
  try {
    rootReal = realpathSync(rootDir);
  } catch {
    return [];
  }

  const out: SwiftUIProjectPreviewItem[] = [];
  const xcodeCache = new Map<string, string | null>();
  let scannedFiles = 0;

  const walk = async (dir: string, depth: number): Promise<void> => {
    if (depth > MAX_SCAN_DEPTH || scannedFiles >= MAX_SCAN_FILES) return;
    let entries;
    try {
      entries = await readdir(dir, { withFileTypes: true });
    } catch {
      return;
    }
    entries.sort((a, b) => a.name.localeCompare(b.name));

    for (const ent of entries) {
      if (scannedFiles >= MAX_SCAN_FILES) break;
      if (ent.name.startsWith('.') && ent.name !== '.swift') continue;
      const full = join(dir, ent.name);
      if (ent.isSymbolicLink()) continue;

      if (ent.isDirectory()) {
        if (SKIP_DIRS.has(ent.name) || ent.name.endsWith('.xcodeproj') || ent.name.endsWith('.xcworkspace') || ent.name.endsWith('.app')) {
          continue;
        }
        await walk(full, depth + 1);
      } else if (ent.isFile() && ent.name.endsWith('.swift')) {
        scannedFiles += 1;
        try {
          const st = await lstat(full);
          if (st.size > MAX_FILE_BYTES) continue;
          const fileReal = realpathSync(full);
          if (!isInsideRoot(rootReal, fileReal)) continue;
          const src = await readFile(fileReal, 'utf8');
          const found = parseSwiftUIPreviewsInSource(src);
          if (!found.length) continue;

          const ctx = await detectSwiftContext(rootReal, fileReal, xcodeCache);
          const relPath = relative(rootReal, fileReal);
          const fileStem = basename(fileReal, '.swift');
          const platformHint = inferPlatformHint(src);

          for (const item of found) {
            const displayTitle =
              item.title === 'Preview' ? fileStem : `${fileStem} — ${item.title}`;
            out.push({
              id: `${relPath}#${item.kind}:${item.previewIndex}`,
              title: displayTitle,
              filePath: fileReal,
              relativePath: relPath,
              line: item.line,
              previewIndex: item.previewIndex,
              kind: item.kind,
              ...(item.declarationName ? { declarationName: item.declarationName } : {}),
              ...(ctx.packageRoot ? { packageRoot: ctx.packageRoot } : {}),
              ...(ctx.moduleName ? { moduleName: ctx.moduleName } : {}),
              ...(ctx.xcodeProject ? { xcodeProject: ctx.xcodeProject } : {}),
              platformHint,
            });
          }
        } catch {
          // Ignore unreadable files
        }
      }
    }
  };

  await walk(rootReal, 0);
  return out.slice(0, 120);
}

/** Reads a single `.swift` source file strictly inside `rootDir` (symlink-safe, <= 512 KiB). */
export async function readSwiftUIPreviewSource(
  rootDir: string,
  relativePath: string,
): Promise<{ source: string; relativePath: string } | null> {
  if (!rootDir || !relativePath || !relativePath.endsWith('.swift')) return null;
  if (relativePath.includes('\0') || relativePath.startsWith('/') || relativePath.startsWith('\\')) return null;
  let rootReal: string;
  try {
    rootReal = realpathSync(rootDir);
  } catch {
    return null;
  }
  const candidate = join(rootReal, relativePath);
  let fileReal: string;
  try {
    fileReal = realpathSync(candidate);
  } catch {
    return null;
  }
  if (!isInsideRoot(rootReal, fileReal)) return null;
  try {
    const st = await lstat(fileReal);
    if (!st.isFile() || st.size > 512 * 1024) return null;
    const source = await readFile(fileReal, 'utf8');
    if (parseSwiftUIPreviewsInSource(source).length === 0) return null;
    return { source, relativePath: relative(rootReal, fileReal) };
  } catch {
    return null;
  }
}

/** Lists available Apple iOS/iPadOS Simulators via `xcrun simctl list devices available -j`. */
export async function listSimulators(): Promise<SimulatorDeviceItem[]> {
  try {
    const { stdout } = await execFileAsync('xcrun', ['simctl', 'list', 'devices', 'available', '-j'], {
      timeout: 8000,
      maxBuffer: 4 * 1024 * 1024,
    });
    const parsed = JSON.parse(stdout) as { devices?: Record<string, Array<Record<string, unknown>>> };
    const devicesMap = parsed.devices ?? {};
    const out: SimulatorDeviceItem[] = [];

    for (const [runtimeKey, list] of Object.entries(devicesMap)) {
      if (!runtimeKey.includes('iOS')) continue;
      const verMatch = runtimeKey.match(/iOS[-.](\d+)[-.](\d+)/);
      const osVersion = verMatch ? `iOS ${verMatch[1]}.${verMatch[2]}` : runtimeKey.split('.').pop() ?? 'iOS';

      for (const dev of list) {
        const udid = typeof dev.udid === 'string' ? dev.udid : '';
        const name = typeof dev.name === 'string' ? dev.name : '';
        const state = typeof dev.state === 'string' ? dev.state : 'Shutdown';
        const isAvailable = dev.isAvailable !== false;
        if (!udid || !name || !isAvailable) continue;
        const lower = name.toLowerCase();
        const deviceFamily: SimulatorDeviceItem['deviceFamily'] = lower.includes('iphone')
          ? 'iphone'
          : lower.includes('ipad')
            ? 'ipad'
            : 'other';
        out.push({
          udid,
          name,
          state,
          runtime: runtimeKey,
          osVersion,
          deviceFamily,
          isAvailable,
        });
      }
    }

    out.sort((a, b) => {
      const aBooted = a.state === 'Booted' ? 0 : 1;
      const bBooted = b.state === 'Booted' ? 0 : 1;
      if (aBooted !== bBooted) return aBooted - bBooted;
      const aPhone = a.deviceFamily === 'iphone' ? 0 : 1;
      const bPhone = b.deviceFamily === 'iphone' ? 0 : 1;
      if (aPhone !== bPhone) return aPhone - bPhone;
      return b.osVersion.localeCompare(a.osVersion, undefined, { numeric: true }) || a.name.localeCompare(b.name);
    });
    return out;
  } catch {
    return [];
  }
}

export interface SimulatorActionResult {
  ok: boolean;
  udid: string;
  action: string;
  screenshotBase64?: string;
}

/** Resolves Xcode 27 `DeviceHub.app` (or classic `Simulator.app`) open arguments. */
function simulatorOpenArgs(udid: string): string[] {
  const deviceHub = '/Applications/Xcode.app/Contents/Applications/DeviceHub.app';
  if (existsSync(deviceHub)) {
    return [deviceHub, '--args', '-CurrentDeviceUDID', udid];
  }
  const classicSim = '/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app';
  if (existsSync(classicSim)) {
    return [classicSim, '--args', '-CurrentDeviceUDID', udid];
  }
  return ['-a', 'Simulator', '--args', '-CurrentDeviceUDID', udid];
}

/** Explicit human-only Apple Simulator actions (`boot`, `open`, `appearance`, `screenshot`). */
export async function performSimulatorAction(opts: {
  udid: string;
  action: 'boot' | 'open' | 'appearance' | 'screenshot';
  appearance?: 'dark' | 'light';
}): Promise<SimulatorActionResult> {
  if (!SIM_UDID_RE.test(opts.udid)) {
    throw new Error('Invalid Simulator UDID.');
  }

  switch (opts.action) {
    case 'boot': {
      try {
        await execFileAsync('xcrun', ['simctl', 'boot', opts.udid], { timeout: 20_000 });
      } catch (err: any) {
        const msg = String(err?.stderr ?? err?.message ?? '');
        if (!/Unable to boot device in current state: Booted/i.test(msg)) {
          throw new Error(msg.trim() || 'Could not boot Simulator.');
        }
      }
      await execFileAsync('open', simulatorOpenArgs(opts.udid), { timeout: 10_000 });
      return { ok: true, udid: opts.udid, action: 'boot' };
    }
    case 'open': {
      await execFileAsync('open', simulatorOpenArgs(opts.udid), { timeout: 10_000 });
      return { ok: true, udid: opts.udid, action: 'open' };
    }
    case 'appearance': {
      const mode = opts.appearance === 'light' ? 'light' : 'dark';
      await execFileAsync('xcrun', ['simctl', 'ui', opts.udid, 'appearance', mode], { timeout: 8000 });
      return { ok: true, udid: opts.udid, action: 'appearance' };
    }
    case 'screenshot': {
      const shotPath = join(tmpdir(), `superspace-sim-${randomUUID()}.png`);
      try {
        await execFileAsync('xcrun', ['simctl', 'io', opts.udid, 'screenshot', '--type=png', shotPath], { timeout: 10_000 });
        const png = await readFile(shotPath);
        return {
          ok: true,
          udid: opts.udid,
          action: 'screenshot',
          screenshotBase64: png.toString('base64'),
        };
      } finally {
        await rm(shotPath, { force: true }).catch(() => {});
      }
    }
  }
}
