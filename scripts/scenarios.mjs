// The checker owns the fixtures. Swift receives only requests, its own saves
// and one answer at a time, after the checker validates the prompt.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtempSync, readFileSync, rmdirSync, unlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { pathToFileURL } from 'node:url';

const spec = resolve(process.env.FOOTPRINT_SPEC ?? '../footprint-spec');
const library = name => import(pathToFileURL(join(spec, 'runners/typescript', name)));
const { load } = await library('bundle.mjs');
const judge = await library('judge.mjs');
const { resumeCase } = await library('resume.mjs');
const pin = '40a29953d4d60d72bccb5889420cd71e37d2f9f26482186d4aa750394f1bff32';
const bundle = load(spec, pin);
const binary = process.env.FOOTPRINT_CHART ?? '.build/debug/footprint-chart';
const claims = ['integer-flow', 'integer-flow-zero', 'integer-flow-negative',
  'approval-live', 'approval-restart', 'approval-null', 'fork-propagate', 'fork-best-effort',
  'subflow-concat', 'subflow-replace'];

function replay(run) {
  const states = judge.readWithFoottrace(run);
  assert.deepEqual(states.root.at(-1), run.state);
  return states;
}

async function visit(request, check, answer) {
  const child = spawn(binary, ['--scenario'], { stdio: ['pipe', 'pipe', 'inherit'], timeout: 15000 });
  const closed = once(child, 'close');
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const send = row => child.stdin.write(JSON.stringify(row) + '\n');
  async function read() {
    const line = await lines.next();
    assert.equal(line.done, false, 'early process exit');
    return JSON.parse(line.value);
  }
  try {
    send(request);
    const first = await read();
    if (check) check(first);
    if (answer) send({ id: first.id, answer: answer.answer });
    child.stdin.end();
    const last = answer ? await read() : first;
    assert.equal((await lines.next()).done, true, 'extra output');
    assert.deepEqual(await closed, [0, null]);
    return { first, last, pid: child.pid };
  } finally {
    if (child.exitCode === null && child.signalCode === null) child.kill();
    await closed;
  }
}

async function approval({ request, expect, resume }) {
  const restart = resume.mode === 'restart';
  const initial = await visit(request, row => {
    assert.deepEqual(row.prompt, expect.prompt);
    assert.deepEqual(row.calls, [1, 1, 0]);
    assert.ok(row.id && row.checkpoint);
    replay(row.history);
  }, restart ? null : resume);
  const { first } = initial;
  const processes = [initial.pid];
  let result = initial.last;
  if (restart) {
    // The first process has exited. Round-trip just the private bytes through a file.
    const dir = mkdtempSync(join(tmpdir(), 'swift-wait-'));
    const file = join(dir, 'wait');
    let checkpoint;
    try {
      writeFileSync(file, Buffer.from(first.checkpoint, 'base64'), { mode: 0o600, flag: 'wx' });
      checkpoint = readFileSync(file).toString('base64');
    } finally {
      unlinkSync(file);
      rmdirSync(dir);
    }
    const fresh = await visit({ ...request, checkpoint }, row => {
      assert.equal(row.id, first.id);
      assert.equal(row.checkpoint, first.checkpoint);
      assert.deepEqual(row.prompt, expect.prompt);
      assert.deepEqual(row.calls, [0, 0, 0]);
      assert.ok(!Object.hasOwn(row, 'history'));
    }, resume);
    processes.push(fresh.pid);
    result = fresh.last;
    result.calls = result.calls.map((count, i) => first.calls[i] + count);
    assert.deepEqual(result.record.initialState, first.history.state);
  }
  assert.deepEqual(result.record.commitLog.map(c => c.runtimeStageId),
    restart ? ['ask#1'] : ['seed#0', 'ask#1']);
  return { ...result, prompt: first.prompt, processes, closedHistory: first.history };
}

const results = { manifest: bundle.digest, claims, core: {}, scenarios: {}, resumes: {}, unsupported: [] };
for (const [id, fixture] of Object.entries(bundle.core)) {
  const run = JSON.parse(execFileSync(binary, [], { input: JSON.stringify(fixture.chart), timeout: 15000 }));
  judge.execution(run, fixture.expect);
  judge.record(run, fixture, bundle.prefixes[id]);
  const positions = replay(run);
  judge.replay(positions, run, fixture, bundle.prefixes[id]);
  results.core[id] = { run, positions };
}
assert.equal(Object.keys(results.core).length, 9);
for (const item of bundle.scenarios) {
  const { id, request } = item;
  if (!claims.includes(id) && id !== 'fork-default') {
    results.unsupported.push(id);
    continue;
  }
  const row = item.resume ? await approval(item) : (await visit(request)).last;
  if (request.kind === 'failure') {
    const joined = row.terminal === 'complete';
    assert.equal(row.joinVisits, Number(joined));
    assert.deepEqual(row.issues, joined ? ['a'] : []);
    assert.equal(row.state.n, 1);
    assert.equal(row.record.commitLog.filter(c => c.runtimeStageId.startsWith('join#')).length,
                 row.joinVisits);
  }
  if (item.expect) judge.scenario(row, item);
  results.scenarios[id] = { ...row, positions: replay(row) };
}
for (const id of claims) assert.ok(results.scenarios[id]);
for (const item of bundle.resumes) {
  results.claims.push(item.id);
  for (const mode of ['live', 'restart']) {
    const row = await resumeCase(item, mode, binary);
    judge.scenario(row, item);
    assert.deepEqual(row.issues, item.request.kind === 'branch-failure' ? ['a'] : []);
    const positions = replay(row);
    for (const [name, child] of Object.entries(row.children)) {
      assert.deepEqual(positions[name].at(-1), child.state);
    }
    results.resumes[item.id + '/' + mode] = { ...row, positions };
  }
}
assert.deepEqual(results.unsupported, []);
assert.equal(Object.keys(results.resumes).length, 8);
console.log(JSON.stringify(results, null, 2));
