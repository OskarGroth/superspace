import { describe, expect, it } from 'vitest';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { Db } from '../server/db.ts';
import { Spaces } from '../server/spaces.ts';
import { parseSwiftUIPreviewsInSource, readSwiftUIPreviewSource, scanSwiftUIPreviews } from '../server/swiftui.ts';
import {
  extractTopLevelImports,
  generateHostPreviewShimSource,
  hoistPreviewableDeclarations,
} from '../server/swiftuiHost.ts';

describe('SwiftUI artifacts & project #Preview scanner', () => {
  it('stores, patches, snapshots revisions, and preserves provenance for kind="swiftui" artifacts', () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-swiftui-spaces-'));
    const db = new Db(join(dir, 'test.db'));
    try {
      const spaces = new Spaces(db);
      const initialCode = `import SwiftUI\nstruct CardView: View {\n  var body: some View { Text("Hello") }\n}\n`;
      const created = spaces.presentFromAgent('sess-1', 'sess-1:call-1', {
        kind: 'swiftui',
        title: 'CardView',
        content: initialCode,
      });
      expect(created.revision).toBe(1);

      const patched = spaces.patchFromAgent('sess-1', 'sess-1:call-2', {
        id: created.id,
        edits: [{ old: 'Text("Hello")', new: 'Text("Updated")' }],
      });
      expect(patched.kind).toBe('swiftui');
      expect(patched.revision).toBe(2);

      const loaded = spaces.readArtifactById(created.id);
      expect(loaded?.kind).toBe('swiftui');
      expect(loaded?.content).toContain('Text("Updated")');
      expect(loaded?.previousRevisions).toContain(1);

      // Cross-session patch on SwiftUI artifact must be rejected (immutable creator provenance)
      expect(() =>
        spaces.patchFromAgent('sess-other', 'sess-other:call-1', {
          id: created.id,
          edits: [{ old: 'Text("Updated")', new: 'Text("Hijacked")' }],
        }),
      ).toThrow(/own session/i);
    } finally {
      db.close();
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('parses named/unnamed #Preview macros and PreviewProvider structs while ignoring nested comments and multiline strings', () => {
    const src = `
import SwiftUI
// #Preview("Commented Out") { Text("Nope") }
/* outer comment
   /* nested */
   #Preview("Inside Block Comment") { Text("Nope") }
*/
let doc = """
#Preview("Inside Multiline String") { Text("Nope") }
"""
struct DemoView: View {
  var body: some View { Text("Hi") }
}
#Preview("Dark Card") {
  DemoView().preferredColorScheme(.dark)
}
#Preview {
  DemoView()
}
struct Legacy_Previews: PreviewProvider {
  static var previews: some View { DemoView() }
}
struct Second_Previews: PreviewProvider {
  static var previews: some View { DemoView() }
}
`;
    const parsed = parseSwiftUIPreviewsInSource(src);
    expect(parsed.map((p) => ({ title: p.title, kind: p.kind, idx: p.previewIndex, name: p.declarationName }))).toEqual([
      { title: 'Dark Card', kind: 'macro', idx: 0, name: undefined },
      { title: 'Preview 2', kind: 'macro', idx: 1, name: undefined },
      { title: 'Legacy', kind: 'provider', idx: 0, name: 'Legacy_Previews' },
      { title: 'Second', kind: 'provider', idx: 1, name: 'Second_Previews' },
    ]);
  });

  it('scans a SwiftPM repository for #Preview blocks and detects packageRoot, moduleName, and platformHint', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-swiftui-scan-'));
    try {
      writeFileSync(join(dir, 'Package.swift'), '// swift-tools-version: 5.10\n');
      mkdirSync(join(dir, 'Sources', 'MyUI'), { recursive: true });
      mkdirSync(join(dir, '.build', 'debug'), { recursive: true });
      writeFileSync(
        join(dir, 'Sources', 'MyUI', 'HeroCard.swift'),
        `import SwiftUI\nimport UIKit\nstruct HeroCard: View { var body: some View { Text("Hero") } }\n#Preview("iPhone Hero") { HeroCard() }\n`,
      );
      // Should be skipped because it's under .build
      writeFileSync(
        join(dir, '.build', 'debug', 'Ignored.swift'),
        `import SwiftUI\n#Preview { Text("Ignored") }\n`,
      );

      const found = await scanSwiftUIPreviews(dir);
      expect(found).toHaveLength(1);
      expect(found[0]?.title).toBe('HeroCard — iPhone Hero');
      expect(found[0]?.moduleName).toBe('MyUI');
      expect(found[0]?.platformHint).toBe('ios');
      expect(found[0]?.packageRoot).toBeTruthy();

      const validSrc = await readSwiftUIPreviewSource(dir, 'Sources/MyUI/HeroCard.swift');
      expect(validSrc?.source).toContain('HeroCard');
      expect(await readSwiftUIPreviewSource(dir, '../escape.swift')).toBeNull();
      expect(await readSwiftUIPreviewSource(dir, 'Package.swift')).toBeNull();
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it('discovers enclosing .xcworkspace, child .xcodeproj, and matching .xcscheme', async () => {
    const root = mkdtempSync(join(tmpdir(), 'ss-swiftui-xcode-'));
    try {
      mkdirSync(join(root, 'Demo.xcworkspace'), { recursive: true });
      mkdirSync(join(root, 'UIDemo', 'UIDemo.xcodeproj', 'xcshareddata', 'xcschemes'), { recursive: true });
      writeFileSync(join(root, 'UIDemo', 'UIDemo.xcodeproj', 'xcshareddata', 'xcschemes', 'UIDemo.xcscheme'), '<Scheme/>');
      mkdirSync(join(root, 'UIDemo', 'UIDemo'), { recursive: true });
      writeFileSync(
        join(root, 'UIDemo', 'UIDemo', 'AuroraView.swift'),
        `import SwiftUI\nimport BackdropUI\nstruct AuroraView: View { var body: some View { Text("Hi") } }\n#Preview("Dark") {\n  AuroraView()\n}\n`,
      );

      const previews = await scanSwiftUIPreviews(root);
      expect(previews).toHaveLength(1);
      const item = previews[0]!;
      expect(item.xcodeWorkspace?.endsWith('Demo.xcworkspace')).toBe(true);
      expect(item.xcodeProject?.endsWith('UIDemo.xcodeproj')).toBe(true);
      expect(item.xcodeScheme).toBe('UIDemo');
      expect(item.xcodeTarget).toBe('UIDemo');
      expect(item.platformHint).toBe('macos');
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it('preserves file imports and hoists @Previewable declarations in @testable import shims', () => {
    const src = [
      'import SwiftUI',
      'import BackdropUI',
      'import Charts',
      'struct Demo: View { var body: some View { Text("Hi") } }',
      '#Preview {',
      '    @Previewable @State var intensity: Double = 0.8',
      '    Demo()',
      '}',
    ].join('\n');

    expect(extractTopLevelImports(src, 'UIDemo')).toEqual(['import BackdropUI', 'import Charts']);
    const hoisted = hoistPreviewableDeclarations('    @Previewable @State var intensity: Double = 0.8\n    Demo()');
    expect(hoisted.properties).toEqual(['    @State var intensity: Double = 0.8']);
    expect(hoisted.body).toBe('Demo()');

    const shim = generateHostPreviewShimSource({
      source: src,
      previewIndex: 0,
      kind: 'macro',
      moduleImport: 'UIDemo',
    });
    expect(shim.code).toContain('import BackdropUI');
    expect(shim.code).toContain('import Charts');
    expect(shim.code).toContain('@testable import UIDemo');
    expect(shim.code).toContain('    @State var intensity: Double = 0.8');
    expect(shim.code).not.toContain('@Previewable');
    expect(shim.code).toContain('@_cdecl("superspace_make_view")');
  });
});
