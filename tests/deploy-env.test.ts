import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';

// Read-DeployEnv (deploy/lib.ps1) run through Windows PowerShell on a temp env file: a value is accepted only when the
// scripts and docker compose read it the same way. Skipped off Windows, where powershell.exe does not exist.
const deployDir = resolve('deploy');
const exampleLines = readFileSync(join(deployDir, '.env.example'), 'utf8').split(/\r?\n/);
const optional = new Set(['TUNNEL_TOKEN', 'ANTHROPIC_API_KEY']);

let dir = '';
let readScript = '';

// A complete env file: every key of .env.example set to a placeholder, with KEY holding the raw value under test.
function envFileWith(key: string, raw: string): string {
  const lines = exampleLines.map((line) => {
    const match = /^([A-Z][A-Z0-9_]*)=/.exec(line);
    if (!match) return line;
    const name = match[1] ?? '';
    if (name === key) return `${key}=${raw}`;
    return optional.has(name) ? `${name}=` : `${name}=placeholder`;
  });
  const path = join(dir, `env-${lines.length}-${Math.random().toString(36).slice(2)}.env`);
  writeFileSync(path, lines.join('\n'));
  return path;
}

function readValue(raw: string): string {
  const out = execFileSync(
    'powershell.exe',
    ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', readScript, '-Lib', join(deployDir, 'lib.ps1'), '-Path', envFileWith('POSTGRES_PASSWORD', raw)],
    { encoding: 'utf8' },
  );
  return out.split(/\r?\n/).filter((line) => line.trim() !== '').pop() ?? '';
}

describe.skipIf(process.platform !== 'win32')('Read-DeployEnv reads a value the way docker compose does', () => {
  beforeAll(() => {
    dir = mkdtempSync(join(tmpdir(), 'deploy-env-'));
    readScript = join(dir, 'read.ps1');
    writeFileSync(
      readScript,
      [
        'param([string]$Lib, [string]$Path)',
        '. $Lib',
        "try { $v = Read-DeployEnv -Path $Path; Write-Output ('OK|' + $v['POSTGRES_PASSWORD']) }",
        "catch { Write-Output ('REFUSED|' + $_.Exception.Message) }",
      ].join('\r\n'),
    );
  });

  afterAll(() => {
    rmSync(dir, { recursive: true, force: true });
  });

  // Raw value as written in deploy/.env, and the value the scripts and compose both read.
  const accepted: [string, string][] = [
    ['plain', 'plain'],
    ["'single $ and # here'", 'single $ and # here'],
    ['"dq"', 'dq'],
    ['{"publicKey":{"kty":"EC","crv":"P-256"},"privateKey":{"d":"x"}}', '{"publicKey":{"kty":"EC","crv":"P-256"},"privateKey":{"d":"x"}}'],
    ['eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoiYW5vbiJ9.c2lnbmF0dXJl=', 'eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoiYW5vbiJ9.c2lnbmF0dXJl='],
    ['p@ss#1', 'p@ss#1'],
    ['a=b', 'a=b'],
    ['E:\\nidus-backups', 'E:\\nidus-backups'],
    ["'a\"b'", 'a"b'],
    ["\"a'b\"", "a'b"],
    ['x"', 'x"'],
  ];

  // Raw values compose reads differently, and the reason the rule gives.
  const refused: [string, string][] = [
    ['X # rotated', 'has a # after a space or tab outside quotes'],
    ['qa$tate', 'has a $ outside single quotes'],
    ['"q" # note', 'has a # after a space or tab outside quotes'],
    [' lead', 'starts or ends with a space or tab'],
    ['trail ', 'starts or ends with a space or tab'],
    ['"a\\b"', 'has a backslash or a double quote inside double quotes'],
    ["'a''b'", 'has a single quote inside single quotes'],
    ['"x', 'starts with a quote it does not end with'],
    ["'x", 'starts with a quote it does not end with'],
  ];

  it.each(accepted)('accepts %s and reads it as %s', (raw, expected) => {
    expect(readValue(raw)).toBe(`OK|${expected}`);
  });

  it.each(refused)('refuses %s (%s), naming the key and not the value', (raw, reason) => {
    const out = readValue(raw);
    expect(out).toBe(`REFUSED|deploy/.env is incomplete/unsafe: POSTGRES_PASSWORD (${reason})`);
    expect(out).not.toContain(raw);
  });
});
