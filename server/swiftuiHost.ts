// Explicit human-triggered host-side SwiftUI `#Preview` compiler and Seatbelt-sandboxed
// `--frame-stream` runner for real `.xcworkspace` / `.xcodeproj` / SwiftPM repositories.
//
// Security invariants (AGENTS.md):
// - Never invoked automatically on scan or by untrusted agent/MCP output — strictly authenticated human UI actions.
// - Never mutates the target repository checkout: all `xcodebuild` DerivedData lives under
//   `~/Library/Caches/Superspace/xcode-previews/<hash>` and per-run shim artifacts live in an isolated temp scratch dir.
// - Re-validates `realpathSync` containment of every `.swift`, `.xcodeproj`, `.xcworkspace`, and `Package.swift` path
//   strictly inside the session's `cwd`.
// - Runs the shim compiler (`swiftc`) and preview renderer (`superspace-swiftui-host --frame-stream`)
//   under strict deny-by-default macOS Seatbelt profiles (`sandbox-exec -p`).

import { execFile, spawn, type ChildProcessWithoutNullStreams } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { constants, existsSync, realpathSync, rmSync } from 'node:fs';
import { mkdir, mkdtemp, open as openFile, readdir, rm, writeFile } from 'node:fs/promises';
import type { ServerResponse } from 'node:http';
import { arch, homedir, tmpdir } from 'node:os';
import { basename, dirname, join, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import type { SwiftUIProjectPreviewItem } from '../shared/types.ts';
import { scanSwiftUIPreviews } from './swiftui.ts';

const execFileAsync = promisify(execFile);

const REPO_ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const SWIFT_IDENT_RE = /^[A-Za-z_][A-Za-z0-9_]{0,127}$/;
const SAFE_IMPORT_RE = /^import\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?[A-Za-z_][A-Za-z0-9_.]*$/;
const MAX_SOURCE_BYTES = 1024 * 1024;
const IDLE_TIMEOUT_MS = 5 * 60 * 1000;

export interface SwiftUICompileDiagnosticItem {
  line: number;
  column: number;
  severity: 'error' | 'warning' | 'note';
  message: string;
}

export interface SwiftUIHostFrame {
  gen: number;
  width: number;
  height: number;
  pngBase64: string;
}

export interface SwiftUIHostRunStartOptions {
  sessionId: string;
  cwd: string;
  previewId: string;
  expectedBuildKind?: 'xcode' | 'swiftpm' | 'standalone';
  expectedContainer?: string;
  expectedScheme?: string;
  width?: number;
  height?: number;
  scale?: number;
  appearance?: 'dark' | 'light';
}

export interface SwiftUIHostInputEvent {
  type: 'mouseDown' | 'mouseUp' | 'mouseMove' | 'mouseDragged' | 'scroll' | 'resize' | 'appearance' | 'keyDown' | 'frameAck';
  x?: number;
  y?: number;
  dx?: number;
  dy?: number;
  button?: number;
  clickCount?: number;
  width?: number;
  height?: number;
  scale?: number;
  mode?: 'dark' | 'light';
  chars?: string;
  keyCode?: number;
  modifiers?: number;
  gen?: number;
}

function isInsideRoot(rootReal: string, candidateReal: string): boolean {
  return candidateReal === rootReal || candidateReal.startsWith(rootReal + sep);
}

function escapeSBPLPath(p: string): string {
  const cleaned = [...p].filter((ch) => {
    const code = ch.charCodeAt(0);
    return code >= 0x20 && code !== 0x7f;
  }).join('');
  return cleaned.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}

function canonicalSeatbeltPath(p: string): string {
  if (!p) return p;
  try {
    return realpathSync(p);
  } catch {
    if (p === '/var' || p.startsWith('/var/') || p === '/tmp' || p.startsWith('/tmp/') || p === '/etc' || p.startsWith('/etc/')) {
      return '/private' + p;
    }
    return p;
  }
}

function seatbeltVariants(p: string): string[] {
  if (!p) return [];
  const canon = canonicalSeatbeltPath(p);
  return canon === p ? [p] : [p, canon];
}

function buildCompilerSeatbeltProfile(
  scratchDir: string,
  readOnlyExtraDirs: string[] = [],
  developerDir?: string,
): string {
  const sSubpaths = seatbeltVariants(scratchDir)
    .map((d) => `    (subpath "${escapeSBPLPath(d)}")`)
    .join('\n');
  const readExtras: string[] = [];
  const mapExtras: string[] = [];
  for (const dir of readOnlyExtraDirs) {
    if (!dir) continue;
    const vs = seatbeltVariants(dir);
    readExtras.push(...vs);
    mapExtras.push(...vs);
  }
  if (developerDir) {
    const vs = seatbeltVariants(developerDir);
    readExtras.push(...vs);
    mapExtras.push(...vs);
  }
  const extraReads = readExtras.map((d) => `    (subpath "${escapeSBPLPath(d)}")`).join('\n');
  const extraMaps = mapExtras.map((d) => `    (subpath "${escapeSBPLPath(d)}")`).join('\n');
  return `(version 1)
(deny default)
(import "system.sb")
(allow process-exec* process-fork)
(allow process-info* (target same-sandbox))
(allow signal (target same-sandbox))
(allow file-read-metadata)
(allow file-map-executable
    (subpath "/System")
    (subpath "/usr")
    (subpath "/Library/Developer")
    (subpath "/Applications/Xcode.app")
    (subpath "/Library/Apple")
${sSubpaths}
${extraMaps}
)
(allow file-read*
    (subpath "/System")
    (subpath "/usr")
    (subpath "/bin")
    (subpath "/sbin")
    (subpath "/Library/Developer")
    (subpath "/Applications/Xcode.app")
    (subpath "/Library/Apple")
    (subpath "/Library/Preferences")
    (subpath "/private/var/db")
    (subpath "/private/var/select")
    (subpath "/private/etc")
    (literal "/dev/null")
    (literal "/dev/urandom")
    (literal "/dev/random")
    (literal "/dev/zero")
${sSubpaths}
${extraReads}
)
(allow file-write*
${sSubpaths}
    (literal "/dev/null")
)
`;
}

function buildHostSeatbeltProfile(
  scratchDir: string,
  hostBinaryPath: string,
  readOnlyExtraDirs: string[] = [],
): string {
  const sSubpaths = seatbeltVariants(scratchDir)
    .map((d) => `    (subpath "${escapeSBPLPath(d)}")`)
    .join('\n');
  const sTmpSubpaths = seatbeltVariants(scratchDir)
    .map((d) => `    (subpath "${escapeSBPLPath(d)}/tmp")`)
    .join('\n');
  const binLiterals = seatbeltVariants(hostBinaryPath)
    .map((d) => `    (literal "${escapeSBPLPath(d)}")`)
    .join('\n');
  const binParentLiterals = seatbeltVariants(dirname(hostBinaryPath))
    .map((d) => `    (literal "${escapeSBPLPath(d)}")`)
    .join('\n');
  const extraList: string[] = [];
  for (const dir of readOnlyExtraDirs) {
    if (!dir) continue;
    extraList.push(...seatbeltVariants(dir));
  }
  const extraSubpaths = extraList.map((d) => `    (subpath "${escapeSBPLPath(d)}")`).join('\n');
  return `(version 1)
(deny default)
(import "system.sb")
(allow process-exec*
${binLiterals}
)
(allow process-info* (target self))
(allow signal (target self))
(allow file-read-metadata)
(allow file-map-executable
    (subpath "/System")
    (subpath "/usr")
    (subpath "/Library/Frameworks")
    (subpath "/Library/Apple")
${sSubpaths}
${extraSubpaths}
${binLiterals}
)
(allow file-read*
    (subpath "/System")
    (subpath "/usr")
    (subpath "/Library/Fonts")
    (subpath "/Library/Frameworks")
    (subpath "/Library/Apple")
    (subpath "/Library/Preferences")
    (subpath "/Library/Application Support/Apple")
    (subpath "/private/var/db")
    (literal "/dev/null")
    (literal "/dev/urandom")
    (literal "/dev/zero")
${sSubpaths}
${extraSubpaths}
${binLiterals}
${binParentLiterals}
)
(allow file-write*
${sTmpSubpaths}
    (literal "/dev/null")
)
(allow mach-lookup
    (global-name "com.apple.windowserver.active")
    (global-name "com.apple.CARenderServer")
    (global-name "com.apple.CoreServices.coreservicesd")
    (global-name "com.apple.fonts")
    (global-name "com.apple.FontObjectsServer")
    (global-name "com.apple.lsd.mapdb")
    (global-name "com.apple.system.opendirectoryd.libinfo")
    (global-name "com.apple.Metal")
    (global-name "com.apple.cvmsServ")
)
(allow iokit-open
    (iokit-user-client-class "AGXDeviceUserClient")
    (iokit-user-client-class "IOAccelerator")
    (iokit-user-client-class "IOSurfaceRootUserClient")
    (iokit-user-client-class "RootDomainUserClient")
)
(allow ipc-posix-shm-read-data)
`;
}

/** Extracts unconditional top-level `import ...` lines (handling trailing comments and distinct scoped imports). */
export function extractTopLevelImports(source: string, excludeModule?: string): string[] {
  const seen = new Set<string>(['import AppKit', 'import SwiftUI']);
  const excludedWhole = new Set<string>(['AppKit', 'SwiftUI']);
  if (excludeModule) excludedWhole.add(excludeModule);
  const out: string[] = [];
  let condDepth = 0;
  for (const rawLine of source.split('\n')) {
    const noComment = rawLine.replace(/\/\/.*$/, '').trim();
    if (!noComment) continue;
    if (/^#if\b/.test(noComment)) { condDepth += 1; continue; }
    if (/^#endif\b/.test(noComment)) { condDepth = Math.max(0, condDepth - 1); continue; }
    if (condDepth > 0) continue;
    if (!noComment.startsWith('import ')) continue;
    const normalized = noComment.replace(/\s+/g, ' ');
    if (!SAFE_IMPORT_RE.test(normalized)) continue;
    const parts = normalized.split(' ');
    const isScoped = parts.length === 3;
    const target = parts[parts.length - 1] ?? '';
    const rootMod = target.split('.')[0] ?? '';
    if (!isScoped && excludedWhole.has(rootMod)) continue;
    if (seen.has(normalized)) continue;
    seen.add(normalized);
    out.push(normalized);
  }
  return out;
}

/** Hoists `@Previewable` property declarations (including multiline balanced initializers) into struct properties. */
export function hoistPreviewableDeclarations(body: string): { properties: string[]; body: string } {
  const properties: string[] = [];
  const remaining: string[] = [];
  const lines = body.split('\n');
  let i = 0;
  while (i < lines.length) {
    const line = lines[i]!;
    const match = line.match(/^(\s*)@Previewable\s+(.+)$/);
    if (match) {
      const declLines = [`    ${match[2]!.trim()}`];
      let balance = 0;
      const updateBalance = (s: string) => {
        for (const ch of s) {
          if (ch === '(' || ch === '[' || ch === '{') balance += 1;
          else if (ch === ')' || ch === ']' || ch === '}') balance -= 1;
        }
      };
      updateBalance(match[2]!);
      i += 1;
      while (i < lines.length && balance > 0) {
        declLines.push(lines[i]!);
        updateBalance(lines[i]!);
        i += 1;
      }
      properties.push(declLines.join('\n'));
    } else {
      remaining.push(line);
      i += 1;
    }
  }
  return { properties, body: remaining.join('\n').trim() };
}

/** Extracts the N-th non-comment `#Preview` block body + stripped source using brace-balanced lexical scanning. */
export function extractMacroPreviewBody(
  source: string,
  previewIndex: number,
): { body: string; strippedSource: string } | null {
  const n = source.length;
  let i = 0;
  let macroCount = 0;

  const skipStringOrComment = (idx: number): number | null => {
    const ch = source[idx];
    const next = idx + 1 < n ? source[idx + 1] : '';
    const next2 = idx + 2 < n ? source[idx + 2] : '';
    if (ch === '/' && next === '/') {
      let j = idx + 2;
      while (j < n && source[j] !== '\n') j += 1;
      return j;
    }
    if (ch === '/' && next === '*') {
      let j = idx + 2;
      let depth = 1;
      while (j + 1 < n && depth > 0) {
        if (source[j] === '/' && source[j + 1] === '*') { depth += 1; j += 2; }
        else if (source[j] === '*' && source[j + 1] === '/') { depth -= 1; j += 2; }
        else { j += 1; }
      }
      return j;
    }
    if (ch === '"') {
      if (next === '"' && next2 === '"') {
        let j = idx + 3;
        while (j + 2 < n) {
          if (source[j] === '\\') { j += 2; continue; }
          if (source[j] === '"' && source[j + 1] === '"' && source[j + 2] === '"') return j + 3;
          j += 1;
        }
        return n;
      }
      let j = idx + 1;
      while (j < n) {
        if (source[j] === '\\') { j += 2; continue; }
        if (source[j] === '"' || source[j] === '\n') return j + 1;
        j += 1;
      }
      return n;
    }
    return null;
  };

  const needle = '#Preview';
  const macroRanges: Array<[number, number]> = [];
  let capturedBody: string | null = null;

  while (i < n) {
    const jumped = skipStringOrComment(i);
    if (jumped !== null) { i = jumped; continue; }
    if (source.startsWith(needle, i)) {
      const after = i + needle.length;
      const afterCh = after < n ? source[after]! : '';
      const boundaryOK = !afterCh || !/[A-Za-z0-9_]/.test(afterCh);
      if (boundaryOK) {
        let j = after;
        while (j < n) {
          const j2 = skipStringOrComment(j);
          if (j2 !== null) { j = j2; continue; }
          if (source[j] === ' ' || source[j] === '\t' || source[j] === '\n' || source[j] === '\r') { j += 1; continue; }
          break;
        }
        if (j < n && source[j] === '(') {
          let pDepth = 1;
          j += 1;
          while (j < n && pDepth > 0) {
            const j2 = skipStringOrComment(j);
            if (j2 !== null) { j = j2; continue; }
            if (source[j] === '(') pDepth += 1;
            else if (source[j] === ')') pDepth -= 1;
            j += 1;
          }
        }
        while (j < n) {
          const j2 = skipStringOrComment(j);
          if (j2 !== null) { j = j2; continue; }
          if (source[j] === ' ' || source[j] === '\t' || source[j] === '\n' || source[j] === '\r') { j += 1; continue; }
          break;
        }
        if (j < n && source[j] === '{') {
          const bodyStart = j + 1;
          let bDepth = 1;
          j += 1;
          while (j < n && bDepth > 0) {
            const j2 = skipStringOrComment(j);
            if (j2 !== null) { j = j2; continue; }
            if (source[j] === '{') bDepth += 1;
            else if (source[j] === '}') bDepth -= 1;
            j += 1;
          }
          const bodyEnd = Math.max(bodyStart, j - 1);
          macroRanges.push([i, j]);
          if (macroCount === previewIndex) {
            capturedBody = source.slice(bodyStart, bodyEnd);
          }
          macroCount += 1;
          i = j;
          continue;
        }
      }
    }
    i += 1;
  }

  if (capturedBody === null) return null;
  const chars = [...source];
  for (const [start, end] of macroRanges) {
    for (let k = start; k < end; k++) {
      if (chars[k] !== '\n') chars[k] = ' ';
    }
  }
  return { body: capturedBody.trim(), strippedSource: chars.join('') };
}

/** Generates compilable Swift shim source exporting `@_cdecl("superspace_make_view")`. */
export function generateHostPreviewShimSource(opts: {
  source: string;
  previewIndex: number;
  kind: 'macro' | 'provider';
  declarationName?: string;
  moduleImport?: string;
}): { code: string; lineOffset: number } {
  const headerLines = ['import AppKit', 'import SwiftUI'];
  if (opts.moduleImport) {
    if (!SWIFT_IDENT_RE.test(opts.moduleImport)) {
      throw new Error(`Invalid Swift module name: ${opts.moduleImport}`);
    }
    for (const imp of extractTopLevelImports(opts.source, opts.moduleImport)) {
      headerLines.push(imp);
    }
    headerLines.push(`@testable import ${opts.moduleImport}`);
  }
  const header = headerLines.join('\n') + '\n';
  const headerCount = headerLines.length;

  if (opts.kind === 'macro') {
    const macro = extractMacroPreviewBody(opts.source, opts.previewIndex);
    if (!macro) {
      throw new Error(`Could not locate #Preview #${opts.previewIndex + 1} in source.`);
    }
    const hoisted = hoistPreviewableDeclarations(macro.body);
    const propBlock = hoisted.properties.length ? hoisted.properties.join('\n') + '\n' : '';
    if (opts.moduleImport) {
      const code = `${header}
private struct _SuperspacePreviewRoot: View {
${propBlock}    var body: some View {
        ${hoisted.body}
    }
}

@_cdecl("superspace_make_view")
public func superspace_make_view() -> UnsafeMutableRawPointer {
    let hosting = NSHostingView(rootView: AnyView(_SuperspacePreviewRoot()))
    return Unmanaged<AnyObject>.passRetained(hosting).toOpaque()
}
`;
      return { code, lineOffset: headerCount + 2 + hoisted.properties.length };
    }
    const code = `${header}${macro.strippedSource}

private struct _SuperspacePreviewRoot: View {
${propBlock}    var body: some View {
        ${hoisted.body}
    }
}

@_cdecl("superspace_make_view")
public func superspace_make_view() -> UnsafeMutableRawPointer {
    let hosting = NSHostingView(rootView: AnyView(_SuperspacePreviewRoot()))
    return Unmanaged<AnyObject>.passRetained(hosting).toOpaque()
}
`;
    return { code, lineOffset: headerCount };
  }

  const decl = opts.declarationName?.trim() ?? '';
  if (!decl || !SWIFT_IDENT_RE.test(decl)) {
    throw new Error(`Could not resolve PreviewProvider '${decl || opts.previewIndex}'.`);
  }
  if (opts.moduleImport) {
    const code = `${header}
@_cdecl("superspace_make_view")
public func superspace_make_view() -> UnsafeMutableRawPointer {
    let hosting = NSHostingView(rootView: AnyView(${decl}.previews))
    return Unmanaged<AnyObject>.passRetained(hosting).toOpaque()
}
`;
    return { code, lineOffset: headerCount };
  }
  const code = `${header}${opts.source}

@_cdecl("superspace_make_view")
public func superspace_make_view() -> UnsafeMutableRawPointer {
    let hosting = NSHostingView(rootView: AnyView(${decl}.previews))
    return Unmanaged<AnyObject>.passRetained(hosting).toOpaque()
}
`;
  return { code, lineOffset: headerCount };
}

export function parseSwiftDiagnostics(output: string, lineOffset: number): SwiftUICompileDiagnosticItem[] {
  const out: SwiftUICompileDiagnosticItem[] = [];
  const seen = new Set<string>();
  const re = /^.+?:(\d+):(\d+):\s+(error|warning|note):\s+(.+)$/;
  for (const line of output.split('\n')) {
    const m = line.match(re);
    if (!m) continue;
    const rawLine = Number(m[1]);
    const col = Number(m[2]);
    const severity = m[3] as 'error' | 'warning' | 'note';
    const message = m[4]!.trim();
    const mappedLine = Math.max(1, rawLine - lineOffset);
    const key = `${mappedLine}:${col}:${severity}:${message}`;
    if (seen.has(key)) continue;
    seen.add(key);
    out.push({ line: mappedLine, column: col, severity, message });
    if (out.length >= 24) break;
  }
  return out;
}

function resolveSwiftUIHostBinary(): string | null {
  const candidates = [
    ...(process.env.SUPERSPACE_SWIFTUI_HOST_BIN ? [process.env.SUPERSPACE_SWIFTUI_HOST_BIN] : []),
    '/Applications/Superspace.app/Contents/Helpers/superspace-swiftui-host',
    join(REPO_ROOT, 'apps', 'macos', '.build', 'release', 'superspace-swiftui-host'),
    join(REPO_ROOT, 'apps', 'macos', '.build', 'debug', 'superspace-swiftui-host'),
  ];
  for (const c of candidates) {
    if (existsSync(c)) return canonicalSeatbeltPath(c);
  }
  return null;
}

interface ToolchainPaths {
  swiftcPath: string;
  sdkPath: string;
  developerDir: string;
}

async function resolveToolchain(): Promise<ToolchainPaths | null> {
  try {
    const [swiftcRes, sdkRes, devRes] = await Promise.all([
      execFileAsync('/usr/bin/xcrun', ['--find', 'swiftc'], { timeout: 6000 }),
      execFileAsync('/usr/bin/xcrun', ['--sdk', 'macosx', '--show-sdk-path'], { timeout: 6000 }),
      execFileAsync('/usr/bin/xcode-select', ['-p'], { timeout: 6000 }),
    ]);
    const swiftcPath = swiftcRes.stdout.trim();
    const sdkPath = sdkRes.stdout.trim();
    const developerDir = devRes.stdout.trim();
    if (!swiftcPath || !sdkPath) return null;
    return { swiftcPath, sdkPath, developerDir };
  } catch {
    return null;
  }
}

async function detectBinaryMinOS(binaryPath: string): Promise<string | null> {
  try {
    const { stdout } = await execFileAsync('/usr/bin/otool', ['-l', binaryPath], { timeout: 5000, maxBuffer: 2 * 1024 * 1024 });
    const m = stdout.match(/\bminos\s+(\d+\.\d+)/);
    return m ? m[1]! : null;
  } catch {
    return null;
  }
}

async function detectHostMacOSMajor(): Promise<string> {
  try {
    const { stdout } = await execFileAsync('/usr/bin/sw_vers', ['-productVersion'], { timeout: 3000 });
    const major = stdout.trim().split('.')[0];
    if (major && /^\d+$/.test(major)) return `${major}.0`;
  } catch {
    // fallback
  }
  return '15.0';
}

interface XcodeLinkArtifacts {
  productsDir: string;
  extraSwiftFlags: string[];
  minosBinary?: string;
}

async function locateXcodeLinkArtifacts(
  derivedDataDir: string,
  targetName: string,
  schemeName?: string,
): Promise<XcodeLinkArtifacts | null> {
  const derivedReal = canonicalSeatbeltPath(derivedDataDir);
  const productsDir = join(derivedReal, 'Build', 'Products', 'Debug');
  if (!existsSync(productsDir)) return null;
  const prodReal = canonicalSeatbeltPath(productsDir);
  // Security invariant: ensure resolved `Build/Products/Debug` cannot escape `derivedDataDir` via symlink.
  if (!isInsideRoot(derivedReal, prodReal)) return null;
  const entries = await readdir(prodReal);

  const flags: string[] = ['-I', prodReal, '-F', prodReal];
  const pkgFrameworks = join(prodReal, 'PackageFrameworks');
  if (existsSync(pkgFrameworks)) {
    flags.push('-F', pkgFrameworks, '-Xlinker', '-rpath', '-Xlinker', pkgFrameworks);
  }
  flags.push('-Xlinker', '-rpath', '-Xlinker', prodReal);

  // 1. Exact `<App>.app/Contents/MacOS/<Target>.debug.dylib` match first (never grab an unrelated cached app!)
  const appDirs = entries.filter((e) => e.endsWith('.app'));
  const sortedApps = [...appDirs].sort((a, b) => {
    const aExact = a.toLowerCase() === `${targetName.toLowerCase()}.app` ? 0 : 1;
    const bExact = b.toLowerCase() === `${targetName.toLowerCase()}.app` ? 0 : 1;
    return aExact - bExact;
  });
  for (const appName of sortedApps) {
    const macOSDir = join(prodReal, appName, 'Contents', 'MacOS');
    if (!existsSync(macOSDir)) continue;
    const exactDylib = join(macOSDir, `${targetName}.debug.dylib`);
    if (existsSync(exactDylib)) {
      flags.push(exactDylib, '-Xlinker', '-rpath', '-Xlinker', macOSDir);
      return { productsDir: prodReal, extraSwiftFlags: flags, minosBinary: exactDylib };
    }
  }

  // 2. Exact framework target (`<Target>.framework/<Target>`)
  const fwBin = join(prodReal, `${targetName}.framework`, targetName);
  if (existsSync(fwBin)) {
    flags.push('-framework', targetName);
    return { productsDir: prodReal, extraSwiftFlags: flags, minosBinary: fwBin };
  }

  // 3. Exact SPM / static object target built by Xcode (`<Target>.o` + sibling dependency `.o` files)
  const targetObj = join(prodReal, `${targetName}.o`);
  if (existsSync(targetObj)) {
    const objs = entries
      .filter((e) => e.endsWith('.o') && !/Tests\.o$/i.test(e))
      .map((e) => join(prodReal, e));
    flags.push(...objs);
    if (existsSync(pkgFrameworks)) {
      const fwEntries = await readdir(pkgFrameworks).catch(() => []);
      for (const fw of fwEntries) {
        if (fw.endsWith('.framework')) {
          flags.push('-framework', fw.slice(0, -'.framework'.length));
        }
      }
    }
    return { productsDir: prodReal, extraSwiftFlags: flags, minosBinary: targetObj };
  }

  // 4. Fallback: `.debug.dylib` inside an `.app` whose bundle name matches the scheme/target
  if (schemeName) {
    const schemeApp = appDirs.find((a) => a.toLowerCase() === `${schemeName.toLowerCase()}.app`);
    if (schemeApp) {
      const macOSDir = join(prodReal, schemeApp, 'Contents', 'MacOS');
      const macEntries = await readdir(macOSDir).catch(() => []);
      const anyDebugDylib = macEntries.find((e) => e.endsWith('.debug.dylib'));
      if (anyDebugDylib) {
        const dylibPath = join(macOSDir, anyDebugDylib);
        flags.push(dylibPath, '-Xlinker', '-rpath', '-Xlinker', macOSDir);
        return { productsDir: prodReal, extraSwiftFlags: flags, minosBinary: dylibPath };
      }
    }
  }

  return { productsDir: prodReal, extraSwiftFlags: flags };
}

interface ActiveHostPreviewRun {
  runId: string;
  sessionId: string;
  previewId: string;
  title: string;
  phase: 'compiling' | 'running' | 'error';
  statusNote: string;
  diagnostics: SwiftUICompileDiagnosticItem[];
  compileDurationMs: number;
  latestFrame: SwiftUIHostFrame | null;
  subscribers: Set<ServerResponse>;
  compileProc: ChildProcessWithoutNullStreams | null;
  helperProc: ChildProcessWithoutNullStreams | null;
  scratchDir: string | null;
  cancelled: boolean;
  lastActivityAt: number;
  hadSubscriber: boolean;
  disconnectReapTimer: ReturnType<typeof setTimeout> | null;
  desiredWidth: number;
  desiredHeight: number;
  desiredScale: number;
  desiredAppearance: 'dark' | 'light';
}

function sendSSE(res: ServerResponse, event: string, data: unknown, allowDropIfBackpressured = false): void {
  try {
    if (res.writableEnded || res.destroyed) return;
    if (allowDropIfBackpressured && res.writableNeedDrain) return;
    res.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
  } catch {
    // ignore broken pipe
  }
}

export class SwiftUIHostPreviewManager {
  private readonly runsBySession = new Map<string, ActiveHostPreviewRun>();
  private readonly runsById = new Map<string, ActiveHostPreviewRun>();
  private readonly idleTimer: ReturnType<typeof setInterval>;

  constructor() {
    this.idleTimer = setInterval(() => this.reapIdleRuns(), 30_000);
    this.idleTimer.unref?.();
  }

  /** Starts an explicit human-confirmed SwiftUI `#Preview` build & sandboxed frame stream on the host Mac. */
  async start(opts: SwiftUIHostRunStartOptions): Promise<{
    runId: string;
    phase: string;
    statusNote: string;
    title: string;
  }> {
    const cwdReal = realpathSync(opts.cwd);
    const previews = await scanSwiftUIPreviews(cwdReal);
    const item = previews.find((p) => p.id === opts.previewId);
    if (!item) {
      throw new Error('Preview not found in active workspace.');
    }
    if (item.platformHint === 'ios') {
      throw new Error('iOS / UIKit previews require Apple Simulator rather than macOS preview host.');
    }

    // Re-validate canonical containment of every workspace path strictly inside cwdReal AND read source
    // immediately via O_NOFOLLOW fd so a symlink swap cannot occur before compilation.
    const fileReal = realpathSync(item.filePath);
    if (!isInsideRoot(cwdReal, fileReal)) {
      throw new Error('Preview file escapes active workspace.');
    }
    let source: string;
    const fh = await openFile(fileReal, constants.O_RDONLY | constants.O_NOFOLLOW);
    try {
      const st = await fh.stat();
      if (!st.isFile() || st.size > MAX_SOURCE_BYTES) {
        throw new Error('Preview file is unreadable or exceeds 1 MiB.');
      }
      source = (await fh.readFile({ encoding: 'utf8' }));
    } finally {
      await fh.close();
    }
    const validateOptionalDir = (p?: string): string | undefined => {
      if (!p) return undefined;
      const r = realpathSync(p);
      if (!isInsideRoot(cwdReal, r)) {
        throw new Error(`Project path escapes active workspace: ${basename(p)}`);
      }
      return r;
    };
    const wsReal = validateOptionalDir(item.xcodeWorkspace);
    const projReal = validateOptionalDir(item.xcodeProject);
    const pkgReal = validateOptionalDir(item.packageRoot);

    // Verify client confirmation matches the resolved build kind, container, and scheme (prevents TOCTOU escalation).
    const resolvedKind: 'xcode' | 'swiftpm' | 'standalone' =
      wsReal || projReal ? 'xcode' : pkgReal && item.moduleName ? 'swiftpm' : 'standalone';
    if (opts.expectedBuildKind && opts.expectedBuildKind !== resolvedKind) {
      throw new Error(`Build target changed (${opts.expectedBuildKind} -> ${resolvedKind}); re-confirm before building.`);
    }
    if (opts.expectedContainer) {
      const resolvedContainer = wsReal ?? projReal ?? pkgReal ?? '';
      if (resolvedContainer !== canonicalSeatbeltPath(opts.expectedContainer) && resolvedContainer !== opts.expectedContainer) {
        throw new Error('Build container changed since confirmation; re-confirm before building.');
      }
    }
    if (opts.expectedScheme) {
      const resolvedScheme = item.xcodeScheme ?? item.moduleName ?? '';
      if (resolvedScheme !== opts.expectedScheme) {
        throw new Error('Build scheme changed since confirmation; re-confirm before building.');
      }
    }

    // Cancel any existing run for this session cleanly before starting a new one.
    this.stopSession(opts.sessionId);

    const runId = randomUUID();
    const initialNote = wsReal || projReal
      ? `Building Xcode scheme ${item.xcodeScheme ?? basename(projReal ?? wsReal!)} on host…`
      : pkgReal && item.moduleName
        ? `Building SwiftPM target ${item.moduleName} on host…`
        : `Compiling ${item.title} on host…`;

    const initW = Math.max(160, Math.min(2400, Number(opts.width ?? 560) || 560));
    const initH = Math.max(160, Math.min(2000, Number(opts.height ?? 620) || 620));
    const initS = Math.max(1, Math.min(3, Number(opts.scale ?? 2) || 2));
    const initApp: 'dark' | 'light' = opts.appearance === 'light' ? 'light' : 'dark';

    const run: ActiveHostPreviewRun = {
      runId,
      sessionId: opts.sessionId,
      previewId: item.id,
      title: item.title,
      phase: 'compiling',
      statusNote: initialNote,
      diagnostics: [],
      compileDurationMs: 0,
      latestFrame: null,
      subscribers: new Set(),
      compileProc: null,
      helperProc: null,
      scratchDir: null,
      cancelled: false,
      lastActivityAt: Date.now(),
      hadSubscriber: false,
      disconnectReapTimer: null,
      desiredWidth: initW,
      desiredHeight: initH,
      desiredScale: initS,
      desiredAppearance: initApp,
    };
    this.runsBySession.set(opts.sessionId, run);
    this.runsById.set(runId, run);

    // Kick off build + sandboxed host asynchronously with explicit rejection handler (never crash host on I/O error).
    void this.executeRun(run, {
      item,
      source,
      wsReal,
      projReal,
      pkgReal,
    }).catch((err: unknown) => {
      const msg = err instanceof Error ? err.message : String(err ?? 'Host preview execution failed');
      this.failRun(run, msg, [{ line: 1, column: 1, severity: 'error', message: msg }]);
    });

    return {
      runId,
      phase: run.phase,
      statusNote: run.statusNote,
      title: run.title,
    };
  }

  /** Attaches an authenticated SSE subscriber to a running or compiling host preview run. */
  attachEvents(sessionId: string, runId: string, res: ServerResponse): boolean {
    const run = this.runsById.get(runId);
    if (!run || run.sessionId !== sessionId || run.cancelled) return false;
    run.lastActivityAt = Date.now();

    res.writeHead(200, {
      'Content-Type': 'text/event-stream',
      'Cache-Control': 'no-cache, no-transform',
      Connection: 'keep-alive',
      'X-Accel-Buffering': 'no',
    });
    run.hadSubscriber = true;
    if (run.disconnectReapTimer) {
      clearTimeout(run.disconnectReapTimer);
      run.disconnectReapTimer = null;
    }
    run.subscribers.add(res);
    sendSSE(res, 'status', {
      runId: run.runId,
      phase: run.phase,
      statusNote: run.statusNote,
      diagnostics: run.diagnostics,
      compileDurationMs: run.compileDurationMs,
    });
    if (run.latestFrame) {
      sendSSE(res, 'frame', run.latestFrame);
    }

    const keepalive = setInterval(() => {
      if (res.writableEnded || res.destroyed) return;
      try { res.write(': ping\n\n'); } catch { /* ignore */ }
    }, 15_000);

    res.on('close', () => {
      clearInterval(keepalive);
      run.subscribers.delete(res);
      // Reap disconnected preview runs cleanly after a 15s grace period (allows transient reconnects without leaking animated orphans)
      if (!run.cancelled && run.subscribers.size === 0 && !run.disconnectReapTimer) {
        run.disconnectReapTimer = setTimeout(() => {
          run.disconnectReapTimer = null;
          if (!run.cancelled && run.subscribers.size === 0) {
            this.terminateRun(run);
          }
        }, 15_000);
        run.disconnectReapTimer.unref?.();
      }
    });
    return true;
  }

  /** Forwards a validated UI interaction event to the sandboxed `superspace-swiftui-host` helper. */
  sendInput(sessionId: string, runId: string, event: SwiftUIHostInputEvent): boolean {
    const run = this.runsById.get(runId);
    if (!run || run.sessionId !== sessionId || run.cancelled) return false;
    run.lastActivityAt = Date.now();
    const clean = this.sanitizeInputEvent(event);
    if (!clean) return false;
    // Record resize/appearance updates arriving while compiling so the helper spawns with latest geometry/theme!
    if (clean.type === 'resize') {
      run.desiredWidth = Number(clean.width);
      run.desiredHeight = Number(clean.height);
      run.desiredScale = Number(clean.scale);
    } else if (clean.type === 'appearance') {
      run.desiredAppearance = clean.mode === 'light' ? 'light' : 'dark';
    }
    if (!run.helperProc) {
      return clean.type === 'resize' || clean.type === 'appearance';
    }
    try {
      run.helperProc.stdin.write(JSON.stringify(clean) + '\n');
      return true;
    } catch {
      return false;
    }
  }

  stopRun(sessionId: string, runId: string): boolean {
    const run = this.runsById.get(runId);
    if (!run || run.sessionId !== sessionId) return false;
    this.terminateRun(run);
    return true;
  }

  stopSession(sessionId: string): void {
    const run = this.runsBySession.get(sessionId);
    if (run) this.terminateRun(run);
  }

  stopAll(syncCleanup = false): void {
    clearInterval(this.idleTimer);
    for (const run of [...this.runsById.values()]) {
      this.terminateRun(run, syncCleanup);
    }
  }

  private sanitizeInputEvent(ev: SwiftUIHostInputEvent): Record<string, unknown> | null {
    switch (ev.type) {
      case 'mouseDown':
      case 'mouseUp':
      case 'mouseMove':
      case 'mouseDragged':
        return {
          type: ev.type,
          x: Number.isFinite(ev.x) ? Number(ev.x) : 0,
          y: Number.isFinite(ev.y) ? Number(ev.y) : 0,
          button: ev.button === 1 ? 1 : 0,
          clickCount: Math.max(1, Math.min(4, Math.round(Number(ev.clickCount ?? 1) || 1))),
        };
      case 'scroll':
        return {
          type: 'scroll',
          x: Number.isFinite(ev.x) ? Number(ev.x) : 200,
          y: Number.isFinite(ev.y) ? Number(ev.y) : 200,
          dx: Number.isFinite(ev.dx) ? Number(ev.dx) : 0,
          dy: Number.isFinite(ev.dy) ? Number(ev.dy) : 0,
        };
      case 'resize':
        return {
          type: 'resize',
          width: Math.max(120, Math.min(2400, Number(ev.width ?? 520) || 520)),
          height: Math.max(120, Math.min(2000, Number(ev.height ?? 600) || 600)),
          scale: Math.max(1, Math.min(3, Number(ev.scale ?? 2) || 2)),
        };
      case 'appearance':
        return {
          type: 'appearance',
          mode: ev.mode === 'light' ? 'light' : 'dark',
        };
      case 'keyDown':
        return {
          type: 'keyDown',
          chars: typeof ev.chars === 'string' ? ev.chars.slice(0, 16) : '',
          keyCode: Math.max(0, Math.min(255, Math.round(Number(ev.keyCode ?? 0) || 0))),
          modifiers: Math.max(0, Math.round(Number(ev.modifiers ?? 0) || 0)),
        };
      case 'frameAck':
        return {
          type: 'frameAck',
          gen: Math.max(0, Math.round(Number(ev.gen ?? 0) || 0)),
        };
      default:
        return null;
    }
  }

  private broadcastStatus(run: ActiveHostPreviewRun): void {
    const payload = {
      runId: run.runId,
      phase: run.phase,
      statusNote: run.statusNote,
      diagnostics: run.diagnostics,
      compileDurationMs: run.compileDurationMs,
    };
    for (const sub of run.subscribers) {
      sendSSE(sub, 'status', payload);
    }
  }

  private failRun(run: ActiveHostPreviewRun, note: string, diagnostics: SwiftUICompileDiagnosticItem[]): void {
    if (run.cancelled) return;
    run.phase = 'error';
    run.statusNote = note;
    run.diagnostics = diagnostics;
    this.broadcastStatus(run);
    if (run.scratchDir) {
      const dir = run.scratchDir;
      run.scratchDir = null;
      void rm(dir, { recursive: true, force: true }).catch(() => {});
    }
  }

  private terminateRun(run: ActiveHostPreviewRun, syncCleanup = false): void {
    if (run.cancelled) return;
    run.cancelled = true;
    if (run.disconnectReapTimer) {
      clearTimeout(run.disconnectReapTimer);
      run.disconnectReapTimer = null;
    }
    if (this.runsBySession.get(run.sessionId)?.runId === run.runId) {
      this.runsBySession.delete(run.sessionId);
    }
    this.runsById.delete(run.runId);
    if (run.compileProc) {
      const cp = run.compileProc;
      run.compileProc = null;
      const pid = cp.pid;
      try { if (pid) process.kill(-pid, 'SIGTERM'); else cp.kill('SIGTERM'); } catch { /* ignore */ }
      if (!syncCleanup) {
        setTimeout(() => { try { if (pid) process.kill(-pid, 'SIGKILL'); else cp.kill('SIGKILL'); } catch { /* ignore */ } }, 400).unref?.();
      } else if (pid) {
        try { process.kill(-pid, 'SIGKILL'); } catch { /* ignore */ }
      }
    }
    if (run.helperProc) {
      const hp = run.helperProc;
      run.helperProc = null;
      try { hp.stdin.end(); } catch { /* ignore */ }
      try { hp.kill('SIGTERM'); } catch { /* ignore */ }
      if (!syncCleanup) {
        setTimeout(() => { try { hp.kill('SIGKILL'); } catch { /* ignore */ } }, 400).unref?.();
      } else {
        try { hp.kill('SIGKILL'); } catch { /* ignore */ }
      }
    }
    for (const sub of run.subscribers) {
      try { sub.end(); } catch { /* ignore */ }
    }
    run.subscribers.clear();
    if (run.scratchDir) {
      const dir = run.scratchDir;
      run.scratchDir = null;
      if (syncCleanup) {
        try { rmSync(dir, { recursive: true, force: true }); } catch { /* ignore */ }
      } else {
        setTimeout(() => {
          void rm(dir, { recursive: true, force: true }).catch(() => {});
        }, 600).unref?.();
      }
    }
  }

  private reapIdleRuns(): void {
    const now = Date.now();
    for (const run of [...this.runsById.values()]) {
      if (now - run.lastActivityAt > IDLE_TIMEOUT_MS && run.subscribers.size === 0) {
        this.terminateRun(run);
      }
    }
  }

  private runTrackedSubprocess(
    run: ActiveHostPreviewRun,
    executable: string,
    args: string[],
    opts: { cwd: string; env: NodeJS.ProcessEnv; timeoutMs: number },
  ): Promise<{ exitCode: number; stdout: string; stderr: string }> {
    return new Promise((resolve) => {
      if (run.cancelled) {
        resolve({ exitCode: -1, stdout: '', stderr: 'Cancelled' });
        return;
      }
      // Spawn in its own process group (`detached: true`) so timeout/cancellation kills all descendant compilers too!
      const proc = spawn(executable, args, {
        cwd: opts.cwd,
        env: opts.env,
        detached: true,
        stdio: ['pipe', 'pipe', 'pipe'],
      });
      run.compileProc = proc;
      let stdout = '';
      let stderr = '';
      let settled = false;
      const maxChars = 256 * 1024;
      const finish = (code: number, extraErr = '') => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (run.compileProc === proc) run.compileProc = null;
        resolve({ exitCode: code, stdout, stderr: extraErr ? `${stderr}\n${extraErr}`.trim() : stderr });
      };
      proc.stdout.on('data', (chunk: Buffer) => {
        if (stdout.length < maxChars) stdout += chunk.toString('utf8');
      });
      proc.stderr.on('data', (chunk: Buffer) => {
        if (stderr.length < maxChars) stderr += chunk.toString('utf8');
      });
      const timer = setTimeout(() => {
        const pid = proc.pid;
        try { if (pid) process.kill(-pid, 'SIGTERM'); else proc.kill('SIGTERM'); } catch { /* ignore */ }
        setTimeout(() => {
          try { if (pid) process.kill(-pid, 'SIGKILL'); else proc.kill('SIGKILL'); } catch { /* ignore */ }
          finish(124, `Timed out after ${Math.round(opts.timeoutMs / 1000)}s`);
        }, 500).unref?.();
      }, opts.timeoutMs);
      proc.on('error', (err) => finish(-1, err.message));
      proc.on('close', (code) => finish(code ?? -1));
    });
  }

  private async executeRun(
    run: ActiveHostPreviewRun,
    ctx: {
      item: SwiftUIProjectPreviewItem;
      source: string;
      wsReal?: string;
      projReal?: string;
      pkgReal?: string;
    },
  ): Promise<void> {
    const startMs = Date.now();
    const helperBin = resolveSwiftUIHostBinary();
    if (!helperBin) {
      this.failRun(run, 'superspace-swiftui-host helper not found on host Mac.', [
        { line: 1, column: 1, severity: 'error', message: 'Install or rebuild Superspace.app on the host Mac.' },
      ]);
      return;
    }

    const toolchain = await resolveToolchain();
    if (run.cancelled) return;
    if (!toolchain) {
      this.failRun(run, 'Xcode / Swift toolchain not found on host Mac.', [
        { line: 1, column: 1, severity: 'error', message: 'Could not resolve macOS swiftc and SDK via xcrun.' },
      ]);
      return;
    }

    const tmpBase = canonicalSeatbeltPath(tmpdir());
    const scratchDir = canonicalSeatbeltPath(await mkdtemp(join(tmpBase, 'ss-swiftui-host-')));
    if (run.cancelled) {
      await rm(scratchDir, { recursive: true, force: true }).catch(() => {});
      return;
    }
    run.scratchDir = scratchDir;
    const scratchTmp = join(scratchDir, 'tmp');
    const scratchHome = join(scratchDir, 'home');
    const moduleCacheDir = join(scratchDir, 'module-cache');
    const shimDir = join(scratchDir, 'shim');
    await Promise.all([
      mkdir(scratchTmp, { recursive: true }),
      mkdir(scratchHome, { recursive: true }),
      mkdir(moduleCacheDir, { recursive: true }),
      mkdir(shimDir, { recursive: true }),
    ]);

    const source = ctx.source;

    const extraSwiftFlags: string[] = [];
    const compilerReadOnlyDirs: string[] = [];
    const hostReadOnlyDirs: string[] = [];
    let moduleImport: string | undefined;
    let targetMinOS: string | null = null;

    // 1. Xcode `.xcworkspace` / `.xcodeproj` build (isolated DerivedData outside target repo!)
    if (ctx.wsReal || ctx.projReal) {
      const containerPath = ctx.wsReal ?? ctx.projReal!;
      const scheme = ctx.item.xcodeScheme || basename(ctx.projReal ?? ctx.wsReal!, ctx.projReal ? '.xcodeproj' : '.xcworkspace');
      const targetMod = ctx.item.xcodeTarget || ctx.item.moduleName || scheme.replace(/[^A-Za-z0-9_]/g, '_');
      const cacheHash = createHash('sha256').update(containerPath).digest('hex').slice(0, 16);
      const derivedDataDir = join(homedir(), 'Library', 'Caches', 'Superspace', 'xcode-previews', cacheHash);
      await mkdir(derivedDataDir, { recursive: true });

      run.statusNote = `Building Xcode scheme “${scheme}” on host…`;
      this.broadcastStatus(run);

      const xcodeArgs: string[] = [];
      if (ctx.wsReal) {
        xcodeArgs.push('-workspace', ctx.wsReal);
      } else if (ctx.projReal) {
        xcodeArgs.push('-project', ctx.projReal);
      }
      xcodeArgs.push(
        '-scheme', scheme,
        '-configuration', 'Debug',
        '-destination', 'platform=macOS',
        '-derivedDataPath', derivedDataDir,
        'CODE_SIGNING_ALLOWED=NO',
        'ONLY_ACTIVE_ARCH=YES',
        'ENABLE_DEBUG_DYLIB=YES',
        'build',
      );

      const buildRes = await this.runTrackedSubprocess(run, '/usr/bin/xcodebuild', xcodeArgs, {
        cwd: dirname(containerPath),
        env: {
          PATH: '/usr/bin:/bin:/usr/sbin:/sbin',
          HOME: homedir(),
          TMPDIR: scratchTmp,
          DEVELOPER_DIR: toolchain.developerDir,
        },
        timeoutMs: 180_000,
      });
      if (run.cancelled) return;
      if (buildRes.exitCode !== 0) {
        const combined = buildRes.stderr + '\n' + buildRes.stdout;
        const parsed = parseSwiftDiagnostics(combined, 0);
        const tail = combined.trim().split('\n').slice(-12).join('\n');
        this.failRun(
          run,
          `Xcode build failed for scheme “${scheme}”`,
          parsed.length ? parsed : [{ line: 1, column: 1, severity: 'error', message: tail.slice(0, 600) || `xcodebuild exited (${buildRes.exitCode})` }],
        );
        return;
      }

      const artifacts = await locateXcodeLinkArtifacts(derivedDataDir, targetMod, scheme);
      if (!artifacts) {
        this.failRun(run, `No macOS Debug build products found for scheme “${scheme}”.`, [
          { line: 1, column: 1, severity: 'error', message: `Expected products under ${derivedDataDir}/Build/Products/Debug.` },
        ]);
        return;
      }
      extraSwiftFlags.push(...artifacts.extraSwiftFlags);
      compilerReadOnlyDirs.push(artifacts.productsDir);
      hostReadOnlyDirs.push(artifacts.productsDir);
      moduleImport = targetMod;
      if (artifacts.minosBinary) {
        targetMinOS = await detectBinaryMinOS(artifacts.minosBinary);
      }
    } else if (ctx.pkgReal && ctx.item.moduleName) {
      // 2. Standalone SwiftPM package target build (strictly confined to its own `spmWorkDir`!)
      const mod = ctx.item.moduleName;
      compilerReadOnlyDirs.push(ctx.pkgReal);
      const spmWorkDir = join(scratchDir, 'spm-work');
      const spmScratch = join(spmWorkDir, 'build');
      const spmHome = join(spmWorkDir, 'home');
      const spmTmp = join(spmWorkDir, 'tmp');
      await Promise.all([
        mkdir(spmScratch, { recursive: true }),
        mkdir(spmHome, { recursive: true }),
        mkdir(spmTmp, { recursive: true }),
      ]);
      // Security invariant: SwiftPM build sandbox can ONLY write inside `spmWorkDir`, NEVER inside `shimDir`!
      const spmProfile = buildCompilerSeatbeltProfile(spmWorkDir, compilerReadOnlyDirs, toolchain.developerDir);
      const spmEnv: NodeJS.ProcessEnv = {
        PATH: '/usr/bin:/bin:/usr/sbin:/sbin',
        HOME: spmHome,
        TMPDIR: spmTmp,
        DEVELOPER_DIR: toolchain.developerDir,
      };
      run.statusNote = `Building SwiftPM target “${mod}” in Seatbelt sandbox…`;
      this.broadcastStatus(run);

      const spmRes = await this.runTrackedSubprocess(
        run,
        '/usr/bin/sandbox-exec',
        [
          '-p', spmProfile,
          '/usr/bin/swift', 'build',
          '--disable-sandbox',
          '--package-path', ctx.pkgReal,
          '--scratch-path', spmScratch,
          '--disable-automatic-resolution',
          '--skip-update',
          '-Xswiftc', '-Xfrontend', '-Xswiftc', '-disable-sandbox',
          '--target', mod,
        ],
        { cwd: spmWorkDir, env: spmEnv, timeoutMs: 90_000 },
      );
      if (run.cancelled) return;
      if (spmRes.exitCode !== 0) {
        const combined = spmRes.stderr + '\n' + spmRes.stdout;
        const parsed = parseSwiftDiagnostics(combined, 0);
        this.failRun(
          run,
          `SwiftPM build failed for target ${mod}`,
          parsed.length ? parsed : [{ line: 1, column: 1, severity: 'error', message: combined.trim().slice(0, 500) }],
        );
        return;
      }

      const binPathRes = await this.runTrackedSubprocess(
        run,
        '/usr/bin/sandbox-exec',
        [
          '-p', spmProfile,
          '/usr/bin/swift', 'build',
          '--disable-sandbox',
          '--package-path', ctx.pkgReal,
          '--scratch-path', spmScratch,
          '--show-bin-path',
        ],
        { cwd: spmWorkDir, env: spmEnv, timeoutMs: 10_000 },
      );
      const debugDir = binPathRes.stdout.trim();
      if (debugDir && existsSync(debugDir)) {
        const debugReal = canonicalSeatbeltPath(debugDir);
        if (isInsideRoot(spmWorkDir, debugReal)) {
          extraSwiftFlags.push('-I', debugReal, '-I', join(debugReal, 'Modules'));
          const modBuildDir = join(debugReal, `${mod}.build`);
          if (existsSync(modBuildDir)) {
            const objs = (await readdir(modBuildDir))
              .filter((f) => f.endsWith('.o'))
              .map((f) => join(modBuildDir, f));
            extraSwiftFlags.push(...objs);
          }
          const libDylib = join(debugReal, `lib${mod}.dylib`);
          if (existsSync(libDylib)) {
            extraSwiftFlags.push('-L', debugReal, `-l${mod}`, '-Xlinker', '-rpath', '-Xlinker', debugReal);
          }
          compilerReadOnlyDirs.push(debugReal);
          hostReadOnlyDirs.push(debugReal);
        }
      }
      moduleImport = mod;
    }

    // 3. Compile tiny `#Preview` shim dylib inside deny-by-default Seatbelt sandbox
    let wrapped: { code: string; lineOffset: number };
    try {
      wrapped = generateHostPreviewShimSource({
        source,
        previewIndex: ctx.item.previewIndex,
        kind: ctx.item.kind,
        declarationName: ctx.item.declarationName,
        moduleImport,
      });
    } catch (err: any) {
      this.failRun(run, String(err?.message ?? 'Failed to extract #Preview'), [
        { line: 1, column: 1, severity: 'error', message: String(err?.message ?? 'Failed to extract #Preview') },
      ]);
      return;
    }

    // Security invariant: `shimDir` was never writable by SwiftPM, AND `flag: 'wx'` refuses to follow any existing file/symlink.
    const srcFile = join(shimDir, 'PreviewWrapper.swift');
    const dylibFile = join(shimDir, 'libSuperspacePreview.dylib');
    await writeFile(srcFile, wrapped.code, { encoding: 'utf8', flag: 'wx' });

    run.statusNote = `Linking #Preview shim for ${ctx.item.title}…`;
    this.broadcastStatus(run);

    const compilerProfile = buildCompilerSeatbeltProfile(scratchDir, compilerReadOnlyDirs, toolchain.developerDir);
    const cpuArch = arch() === 'arm64' ? 'arm64' : 'x86_64';
    const minOS = targetMinOS ?? (await detectHostMacOSMajor());

    const swiftcArgs = [
      '-p', compilerProfile,
      toolchain.swiftcPath,
      '-sdk', toolchain.sdkPath,
      '-target', `${cpuArch}-apple-macos${minOS}`,
      '-emit-library',
      '-Onone',
      '-Xfrontend', '-disable-sandbox',
      '-module-cache-path', moduleCacheDir,
      '-suppress-warnings',
      '-o', dylibFile,
      srcFile,
      ...extraSwiftFlags,
    ];

    const compileRes = await this.runTrackedSubprocess(run, '/usr/bin/sandbox-exec', swiftcArgs, {
      cwd: shimDir,
      env: {
        PATH: '/usr/bin:/bin:/usr/sbin:/sbin',
        HOME: scratchHome,
        TMPDIR: scratchTmp,
        DEVELOPER_DIR: toolchain.developerDir,
      },
      timeoutMs: 45_000,
    });
    if (run.cancelled) return;

    const elapsedMs = Date.now() - startMs;
    if (compileRes.exitCode !== 0 || !existsSync(dylibFile)) {
      const combined = compileRes.stderr || compileRes.stdout;
      const parsed = parseSwiftDiagnostics(combined, wrapped.lineOffset);
      this.failRun(
        run,
        `Shim compile failed (${elapsedMs}ms)`,
        parsed.length ? parsed : [{ line: 1, column: 1, severity: 'error', message: combined.trim().slice(0, 600) || `swiftc exited (${compileRes.exitCode})` }],
      );
      return;
    }

    // 4. Spawn `superspace-swiftui-host --frame-stream` inside deny-by-default Seatbelt sandbox
    // Use latest `desiredWidth`/`desiredHeight`/`desiredScale`/`desiredAppearance` in case client resized during build!
    const hostProfile = buildHostSeatbeltProfile(scratchDir, helperBin, hostReadOnlyDirs);
    const helperProc = spawn(
      '/usr/bin/sandbox-exec',
      [
        '-p', hostProfile,
        helperBin,
        '--dylib', dylibFile,
        '--frame-stream',
        '--width', String(run.desiredWidth),
        '--height', String(run.desiredHeight),
        '--scale', String(run.desiredScale),
        '--appearance', run.desiredAppearance,
      ],
      {
        cwd: shimDir,
        env: {
          PATH: '/usr/bin:/bin:/usr/sbin:/sbin',
          HOME: scratchHome,
          TMPDIR: scratchTmp,
        },
        stdio: ['pipe', 'pipe', 'pipe'],
      },
    );
    run.helperProc = helperProc;
    run.compileDurationMs = elapsedMs;
    run.statusNote = `Live Remote Host · ${elapsedMs}ms`;

    const MAX_STDOUT_LINE_BYTES = 8 * 1024 * 1024;
    let stdoutBuf = '';
    let stderrBuf = '';
    helperProc.stderr.on('data', (chunk: Buffer) => {
      if (stderrBuf.length < 16_384) stderrBuf += chunk.toString('utf8');
    });

    helperProc.stdout.on('data', (chunk: Buffer) => {
      if (run.cancelled) return;
      stdoutBuf += chunk.toString('utf8');
      if (stdoutBuf.length > MAX_STDOUT_LINE_BYTES) {
        this.failRun(run, 'Host preview frame exceeded 8 MiB limit.', [
          { line: 1, column: 1, severity: 'error', message: 'Preview helper emitted oversized stdout frame.' },
        ]);
        this.terminateRun(run);
        return;
      }
      let nlIdx = stdoutBuf.indexOf('\n');
      while (nlIdx !== -1) {
        const line = stdoutBuf.slice(0, nlIdx).trim();
        stdoutBuf = stdoutBuf.slice(nlIdx + 1);
        nlIdx = stdoutBuf.indexOf('\n');
        if (!line) continue;
        try {
          const msg = JSON.parse(line) as Record<string, unknown>;
          if (msg.type === 'frame' && typeof msg.pngBase64 === 'string') {
            const frame: SwiftUIHostFrame = {
              gen: Number(msg.gen ?? 1),
              width: Number(msg.width ?? 0),
              height: Number(msg.height ?? 0),
              pngBase64: msg.pngBase64,
            };
            run.latestFrame = frame;
            // NOTE: Never refresh `run.lastActivityAt` on outgoing frames so disconnected animated previews still expire!
            if (run.phase !== 'running') {
              run.phase = 'running';
              this.broadcastStatus(run);
            }
            for (const sub of run.subscribers) {
              sendSSE(sub, 'frame', frame, true);
            }
          } else if (msg.type === 'error' && typeof msg.message === 'string') {
            this.failRun(run, msg.message, [{ line: 1, column: 1, severity: 'error', message: msg.message }]);
            this.terminateRun(run);
          }
        } catch {
          // ignore malformed line
        }
      }
    });

    helperProc.on('close', (code) => {
      if (run.helperProc === helperProc) run.helperProc = null;
      if (run.cancelled) return;
      if (code !== 0) {
        const errText = stderrBuf.trim().slice(0, 400);
        this.failRun(
          run,
          errText || `Host preview exited (status ${code ?? -1})`,
          [{ line: 1, column: 1, severity: 'error', message: errText || `Host preview exited (status ${code ?? -1})` }],
        );
      }
    });
  }
}
