import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';

// Read-DeployEnv (deploy/lib.ps1) run through Windows PowerShell on a temp env file. The tests check the scripts' reading of
// each value they accept (the value compose reads too), and the refusal of each line or value compose reads differently.
// Skipped off Windows, where powershell.exe does not exist.
const deployDir = resolve('deploy');
const exampleLines = readFileSync(join(deployDir, '.env.example'), 'utf8').split(/\r?\n/);
const optional = new Set(['TUNNEL_TOKEN', 'ANTHROPIC_API_KEY']);

let dir = '';
let readScript = '';

// A complete env file: every key of .env.example set to a placeholder, with `key` holding the raw value under test.
// Extra lines are appended after the example's keys, and eol sets the line ending.
function envText(raw: string, extra: string[] = [], eol = '\n', key = 'POSTGRES_PASSWORD'): string {
  const lines = exampleLines.map((line) => {
    const match = /^([A-Z][A-Z0-9_]*)=/.exec(line);
    if (!match) return line;
    const name = match[1] ?? '';
    if (name === key) return `${key}=${raw}`;
    return optional.has(name) ? `${name}=` : `${name}=placeholder`;
  });
  return [...lines, ...extra].join(eol);
}

// Runs Read-DeployEnv on an env file with this text, and prints the value of `key`. The last output line is OK|<value>
// or REFUSED|<message>.
function readText(text: string, key = 'POSTGRES_PASSWORD'): string {
  const path = join(dir, `env-${Math.random().toString(36).slice(2)}.env`);
  writeFileSync(path, text);
  const out = execFileSync(
    'powershell.exe',
    ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', readScript, '-Lib', join(deployDir, 'lib.ps1'), '-Path', path, '-Key', key],
    { encoding: 'utf8' },
  );
  return out.split(/\r?\n/).filter((line) => line.trim() !== '').pop() ?? '';
}

describe.skipIf(process.platform !== 'win32')("Read-DeployEnv: the scripts' reading of accepted values, and refusal of what compose reads differently", () => {
  beforeAll(() => {
    dir = mkdtempSync(join(tmpdir(), 'deploy-env-'));
    readScript = join(dir, 'read.ps1');
    writeFileSync(
      readScript,
      [
        'param([string]$Lib, [string]$Path, [string]$Key)',
        '. $Lib',
        "try { $v = Read-DeployEnv -Path $Path; Write-Output ('OK|' + $v[$Key]) }",
        "catch { Write-Output ('REFUSED|' + $_.Exception.Message) }",
      ].join('\r\n'),
    );
  });

  afterAll(() => {
    rmSync(dir, { recursive: true, force: true });
  });

  // Raw value as written in deploy/.env, and the value the scripts read, which compose reads the same. These sit under
  // JWT_SECRET, a key without the password rule: POSTGRES_PASSWORD must be letters and digits only.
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

  // Raw values compose reads differently, and the reason the rule gives. POSTGRES_PASSWORD must also be letters and digits.
  const refused: [string, string][] = [
    ['X # rotated', 'has a # after whitespace outside quotes'],
    ['qa$tate', 'has a $ outside single quotes'],
    ['"q" # note', 'has a # after whitespace outside quotes'],
    [' lead', 'starts or ends with whitespace'],
    ['trail ', 'starts or ends with whitespace'],
    ['value\u00a0', 'starts or ends with whitespace'],
    ['"a\\b"', 'has a backslash or a double quote inside double quotes'],
    ["'a''b'", 'has a single quote inside single quotes'],
    ["'x\\'", 'ends with a backslash inside single quotes'],
    ['"x', 'starts with a quote it does not end with'],
    ["'x", 'starts with a quote it does not end with'],
    ['p@ss', 'must be letters and digits only'],
  ];

  it.each(accepted)('reads %s as %s', (raw, expected) => {
    expect(readText(envText(raw, [], '\n', 'JWT_SECRET'), 'JWT_SECRET')).toBe(`OK|${expected}`);
  });

  it('reads letters and digits as POSTGRES_PASSWORD', () => {
    expect(readText(envText('a1B2c3'))).toBe('OK|a1B2c3');
  });

  it.each(refused)('refuses %s (%s), naming the key and not the value', (raw, reason) => {
    const out = readText(envText(raw));
    expect(out).toBe(`REFUSED|deploy/.env is incomplete/unsafe: POSTGRES_PASSWORD (${reason})`);
    expect(out).not.toContain(raw);
  });

  it('reads a CRLF file the same as an LF file', () => {
    expect(readText(envText('plain', [], '\r\n'))).toBe('OK|plain');
  });

  it.each([
    ['an indented KEY=value line', '  EXTRA_KEY=SECRETVALUE123'],
    ['an export line', 'export EXTRA_KEY=SECRETVALUE123'],
    ['a line with spaces around =', 'EXTRA_KEY = SECRETVALUE123'],
  ])('refuses %s, naming its line and key and not the value', (_, line) => {
    const out = readText(envText('plain', [line]));
    expect(out).toMatch(/^REFUSED\|deploy\/\.env is incomplete\/unsafe: line \d+ EXTRA_KEY \(not a plain KEY=value line at column 0\)$/);
    expect(out).not.toContain('SECRETVALUE123');
  });

  it('refuses a key set twice, naming both lines and not the value', () => {
    const out = readText(envText('plain', ['POSTGRES_PASSWORD=SECRETVALUE123']));
    expect(out).toMatch(/^REFUSED\|deploy\/\.env is incomplete\/unsafe: POSTGRES_PASSWORD \(set twice, on lines \d+ and \d+\)/);
    expect(out).not.toContain('SECRETVALUE123');
  });
});
