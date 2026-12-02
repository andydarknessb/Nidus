import { describe, expect, it } from 'vitest';
import { mergeImportMaps, readFunctionMaps } from '../deploy/import-map.mjs';

describe('mergeImportMaps', () => {
  it('unions the maps', () => {
    expect(mergeImportMaps([{ a: 'npm:a@1' }, { a: 'npm:a@1', b: 'jsr:b@2' }])).toEqual({ a: 'npm:a@1', b: 'jsr:b@2' });
  });

  it('refuses one name mapped two ways', () => {
    expect(() => mergeImportMaps([{ a: 'npm:a@1' }, { a: 'npm:a@2' }])).toThrow(/"a" is mapped two ways/);
  });

  it('covers every import the four functions declare', () => {
    const merged = mergeImportMaps(readFunctionMaps('supabase/functions'));
    expect(Object.keys(merged).sort()).toEqual(['@anthropic-ai/sdk', '@negrel/webpush', '@supabase/supabase-js', 'ical.js']);
  });
});
