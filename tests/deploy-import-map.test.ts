import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, readdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import { mergeImportMaps, readFunctionMaps } from '../deploy/import-map.mjs';

const functionsDir = 'supabase/functions';

// Every import or export that names a module, in the .ts files under a folder.
function specifiersUnder(dir: string): string[] {
  const pattern = /(?:\bfrom\s*|\bimport\s*\(\s*|\bimport\s+)['"]([^'"]+)['"]/g;
  const found: string[] = [];
  for (const file of readdirSync(dir, { recursive: true }).map(String).filter((f) => f.endsWith('.ts'))) {
    for (const match of readFileSync(join(dir, file), 'utf8').matchAll(pattern)) found.push(match[1] ?? '');
  }
  return found;
}

describe('mergeImportMaps', () => {
  it('unions the maps', () => {
    expect(mergeImportMaps([{ a: 'npm:a@1' }, { a: 'npm:a@1', b: 'jsr:b@2' }])).toEqual({ a: 'npm:a@1', b: 'jsr:b@2' });
  });

  it('refuses one name mapped two ways', () => {
    expect(() => mergeImportMaps([{ a: 'npm:a@1' }, { a: 'npm:a@2' }])).toThrow(/"a" is mapped two ways/);
  });

  it('covers every import the four functions declare', () => {
    const merged = mergeImportMaps(readFunctionMaps(functionsDir));
    expect(Object.keys(merged).sort()).toEqual(['@anthropic-ai/sdk', '@negrel/webpush', '@supabase/supabase-js', 'ical.js']);
  });
});

describe('import-map.mjs as a script', () => {
  it('writes exactly the merged map, as UTF-8 without a byte-order mark and with LF line ends', () => {
    const out = join(mkdtempSync(join(tmpdir(), 'import-map-')), 'deno.jsonc');
    execFileSync(process.execPath, ['deploy/import-map.mjs', functionsDir, out], { stdio: 'pipe' });
    const text = readFileSync(out, 'utf8');
    expect(JSON.parse(text)).toEqual({ imports: mergeImportMaps(readFunctionMaps(functionsDir)) });
    expect(text.charCodeAt(0)).toBe('{'.charCodeAt(0));
    expect(text).not.toContain('\r');
  });

  it('exits non-zero when called without its two arguments', () => {
    expect(() => execFileSync(process.execPath, ['deploy/import-map.mjs'], { stdio: 'pipe' })).toThrow();
  });
});

describe('the runner resolves every bare import', () => {
  it('has a key in the merged map for each bare specifier under supabase/functions', () => {
    const merged = mergeImportMaps(readFunctionMaps(functionsDir));
    const bare = specifiersUnder(functionsDir).filter((s) => !/^(\.|\/|npm:|jsr:|node:|https?:)/.test(s));
    expect(bare.length).toBeGreaterThan(0);
    expect(bare.filter((s) => !Object.hasOwn(merged, s))).toEqual([]);
  });
});
