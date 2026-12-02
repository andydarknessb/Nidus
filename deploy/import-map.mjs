// Merges the four functions' deno.json import maps into the one map the runner reads (spec 0021, ruling 2).
// Run as a script: node deploy/import-map.mjs <functionsDir> <outFile>
import { existsSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

export function mergeImportMaps(maps) {
  const merged = {};
  for (const map of maps) {
    for (const [name, target] of Object.entries(map)) {
      if (Object.hasOwn(merged, name) && merged[name] !== target) {
        throw new Error(`import name "${name}" is mapped two ways: ${merged[name]} and ${target}`);
      }
      merged[name] = target;
    }
  }
  return merged;
}

export function readFunctionMaps(dir) {
  return readdirSync(dir, { withFileTypes: true })
    .filter((entry) => entry.isDirectory() && existsSync(join(dir, entry.name, 'deno.json')))
    .map((entry) => JSON.parse(readFileSync(join(dir, entry.name, 'deno.json'), 'utf8')).imports ?? {});
}

// shortcut: names left in the output file by an earlier run stay until the file is deleted; a name a function
// declares always takes the function's value, so a version bump never trips the two-ways refusal.
function keptImports(outFile, declared) {
  if (!existsSync(outFile)) return {};
  const { imports = {} } = JSON.parse(readFileSync(outFile, 'utf8'));
  return Object.fromEntries(Object.entries(imports).filter(([name]) => !Object.hasOwn(declared, name)));
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  const [functionsDir, outFile] = process.argv.slice(2);
  if (!functionsDir || !outFile) {
    console.error('usage: node deploy/import-map.mjs <functionsDir> <outFile>');
    process.exit(2);
  }
  try {
    const declared = mergeImportMaps(readFunctionMaps(resolve(functionsDir)));
    const imports = Object.fromEntries(Object.entries({ ...keptImports(resolve(outFile), declared), ...declared }).sort());
    writeFileSync(resolve(outFile), JSON.stringify({ imports }, null, 2) + '\n');
    console.log(`wrote ${Object.keys(imports).length} import names to ${outFile}`);
  } catch (error) {
    console.error(error instanceof Error ? error.message : error);
    process.exit(1);
  }
}
