// Merges the functions' deno.json import maps into the one map the runner reads (spec 0021, ruling 2).
// Run as a script: node deploy/import-map.mjs <functionsDir> <outFile>. The output is exactly the merged map.
import { existsSync, readFileSync, readdirSync, realpathSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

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

// Real paths, so the script runs the same when the repo or node_modules is reached through a junction.
function isScriptRun() {
  if (!process.argv[1]) return false;
  try {
    return realpathSync(resolve(process.argv[1])) === realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isScriptRun()) {
  const [functionsDir, outFile] = process.argv.slice(2);
  if (!functionsDir || !outFile) {
    console.error('usage: node deploy/import-map.mjs <functionsDir> <outFile>');
    process.exit(2);
  }
  try {
    const merged = mergeImportMaps(readFunctionMaps(resolve(functionsDir)));
    const imports = Object.fromEntries(Object.keys(merged).sort().map((name) => [name, merged[name]]));
    writeFileSync(resolve(outFile), JSON.stringify({ imports }, null, 2) + '\n');
    console.log(`wrote ${Object.keys(imports).length} import names to ${outFile}`);
  } catch (error) {
    console.error(error instanceof Error ? error.message : error);
    process.exit(1);
  }
}
