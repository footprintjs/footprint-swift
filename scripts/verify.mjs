// The executable only receives the chart. Expected records stay in this process.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readdirSync, readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const spec = resolve(process.env.FOOTPRINT_SPEC ?? join(root, '../footprint-spec'));
const cases = join(spec, 'cases');
const { verify } = await import(pathToFileURL(join(spec, 'runners/typescript/verify.mjs')));
const files = readdirSync(cases).filter(name => name.endsWith('.json')).sort();
assert.ok(files.length, 'no shared cases');

function build() {
  const flags = process.env.SWIFT_SCRATCH_PATH ? ['--scratch-path', process.env.SWIFT_SCRATCH_PATH] : [];
  execFileSync('swift', ['build', ...flags, '--product', 'footprint-chart'], { cwd: root, stdio: 'inherit' });
  const dir = execFileSync('swift', ['build', ...flags, '--show-bin-path'], { cwd: root, encoding: 'utf8' });
  return join(dir.trim(), 'footprint-chart');
}
const binary = process.env.FOOTPRINT_CHART || build();
let passed = 0;
for (const file of files) {
  const fixture = JSON.parse(readFileSync(join(cases, file), 'utf8'));
  try {
    const output = execFileSync(binary, [], { encoding: 'utf8', input: JSON.stringify(fixture.chart) });
    verify(JSON.parse(output), fixture);
    console.log('PASS', file);
    passed++;
  } catch (err) {
    console.error('FAIL', file, err);
    process.exitCode = 1;
  }
}
console.log(`${passed}/${files.length} Swift records passed the shared verifier and Foottrace replay.`);
