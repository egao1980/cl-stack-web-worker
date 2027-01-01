// node run.js VM.js WORLD.mir JS-FILES: serve-message with a real host: setTimeout, the
// bridge of js-bridge-backend-miser and late-answers.js. run.lisp has the operations.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const [vm, world, files] = process.argv.slice(2).map((file) => path.resolve(file));
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

(async () => {
  const scripts = fs.readFileSync(files, 'utf8').trim().split('\n');
  require(scripts.find((file) => file.endsWith('/js-bridge.js'))); // the others need it
  scripts.forEach((file) => require(file));
  for (const method of ['debug', 'info', 'warn', 'error']) console[method] = () => {};
  const miser = await require(vm)(jsBridge.vmOptions());
  miser.boot(new Uint8Array(fs.readFileSync(world)));
  const memory = miser.HEAPU8.length;
  const kernel = miser.call('worker-world:start', '');
  // The thread stacks of a VM that has no threads would be 12 MiB (#10).
  if (kernel === 'fibers') assert.ok(miser.HEAPU8.length - memory < 8 << 20, `the start takes ${(miser.HEAPU8.length - memory) / (1 << 20)} MiB`);
  const entry = (text) => miser.call('worker-world:entry', text);
  jsBridge.connect(entry);

  let answers = []; // [id, value, 'now' or 'late'] in the order the page gets them
  const got = (text, when) => {
    const answer = JSON.parse(text);
    answers.push([answer.id, answer.ok ? answer.value : answer.error.message, when]);
  };
  webWorkerHost.postAnswer = (text) => got(text, 'late');
  let lastId = 0;
  const post = (op, args) => {
    const text = entry(JSON.stringify({ kind: 'call', id: ++lastId, op, args }));
    if (text !== '') got(text, 'now');
    return lastId;
  };
  const until = async (count) => {
    for (let i = 0; answers.length < count && i < 2000; i++) await sleep(5);
    assert.equal(answers.length, count, JSON.stringify(answers));
    return answers.splice(0);
  };
  const check = async (name, test) => {
    lastId = 0;
    const began = performance.now();
    await test();
    console.log(`  ok   ${name} (${(performance.now() - began).toFixed(0)} ms)`);
  };

  console.log(`kernel: ${kernel}`);
  await check('an operation that does not wait is answered by its own message', async () => {
    post('echo', 'a');
    assert.deepEqual(answers.splice(0), [[1, 'a', 'now']]);
  });
  await check('an operation that sleeps is answered later, and messages keep their order', async () => {
    post('nap', 0.6); // longer than the turns of the messages after it
    for (const key of ['x', 'y', 'z']) post('echo', key);
    assert.deepEqual(answers, []);
    assert.deepEqual(await until(4), [[1, 0.6, 'late'], [2, 'x', 'late'], [3, 'y', 'late'], [4, 'z', 'late']]);
  });
  await check('independent operations sleep side by side and hold nothing up', async () => {
    const began = performance.now();
    post('nap-apart', 0.9);
    post('nap-apart', 0.5);
    post('echo', 'now');
    assert.deepEqual(answers.splice(0), [[3, 'now', 'now']]);
    assert.deepEqual(await until(2), [[2, 0.5, 'late'], [1, 0.9, 'late']]);
    assert.ok(performance.now() - began < 1300);
  });
  await check('an operation waits for what JavaScript answers later', async () => {
    jsBridge.register('slow.double', async (n) => { await sleep(40); return 2 * n; });
    post('ask', 21);
    post('echo', 'after');
    assert.deepEqual(await until(2), [[1, 42, 'late'], [2, 'after', 'late']]);
  });
  await check('run waits for timers, submit works in a thread', async () => {
    post('run', 0.05);
    assert.deepEqual(await until(1), [[1, ['timer', 'submitted', 'after'], 'late']]);
  });
  await check('a late failure is a failure', async () => {
    post('fail', 0.15);
    assert.deepEqual(await until(1), [[1, 'too late', 'late']]);
  });
  if (kernel === 'fibers') {
    await check('a computation that yields leaves JavaScript its turns', async () => {
      let ticks = 0;
      const ticker = setInterval(() => { ticks++; }, 5);
      post('compute', 0.3);
      post('echo', 'after');
      await until(2);
      clearInterval(ticker);
      assert.ok(ticks > 10, `${ticks} ticks`);
    });
  }
  await sleep(20);
  assert.deepEqual(jsBridge.openCalls(), [], 'no timer is left');

  const times = [];
  for (let i = 0; i < 300; i++) {
    const began = performance.now();
    entry(JSON.stringify({ kind: 'call', id: i, op: 'echo', args: { type: 'move', x: 120, y: 45, buttons: 1 } }));
    times.push(performance.now() - began);
  }
  times.sort((a, b) => a - b);
  console.log(`one call, median of 300: ${times[150].toFixed(2)} ms`);
  process.exit(0);
})().catch((error) => {
  process.stderr.write(`${error.stack}\n`);
  process.exit(1);
});
