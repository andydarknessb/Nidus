// Types for import-map.mjs, so the test (strict TypeScript) can import it.
export function mergeImportMaps(maps: Record<string, string>[]): Record<string, string>;
export function readFunctionMaps(dir: string): Record<string, string>[];
