const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync('priv/static/assets/app.js', 'utf8');
const start = source.indexOf('const PersistExplorer = {');
const end = source.indexOf('\n};\n', start) + 4;
const context = {};
vm.runInNewContext(source.slice(start, end).replace('const PersistExplorer =', 'globalThis.PersistExplorer ='), context);

function setup(stored) {
  const storage = new Map(stored === undefined ? [] : [['beamdash:explorer', stored]]);
  context.localStorage = {
    getItem: key => (storage.has(key) ? storage.get(key) : null),
    setItem: (key, value) => storage.set(key, value),
  };
  const events = {pushed: [], handlers: {}};
  const hook = {
    ...context.PersistExplorer,
    el: {dataset: {persistKey: 'explorer'}},
    pushEvent: (name, payload) => events.pushed.push([name, payload]),
    handleEvent: (name, fn) => { events.handlers[name] = fn; },
  };
  hook.mounted();
  return {hook, storage, events};
}

test('restores saved settings on mount', () => {
  const e = setup(JSON.stringify({size: 20, sort: ['flight', 'asc']}));
  const [[name, payload]] = e.events.pushed;
  assert.equal(name, 'restore_settings');
  assert.deepEqual(JSON.parse(JSON.stringify(payload)), {size: 20, sort: ['flight', 'asc']});
});

test('sends nothing on mount when nothing is saved', () => {
  const e = setup();
  assert.deepEqual(e.events.pushed, []);
});

test('ignores a saved value that is not valid JSON', () => {
  const e = setup('{not json');
  assert.deepEqual(e.events.pushed, []);
});

test('writes settings under the page key when the server asks', () => {
  const e = setup();
  e.events.handlers.save_settings({size: 50, sort: null});
  assert.equal(e.storage.get('beamdash:explorer'), '{"size":50,"sort":null}');
});

test('a storage that refuses the write does not throw', () => {
  const e = setup();
  context.localStorage.setItem = () => { throw new Error('QuotaExceededError'); };
  assert.doesNotThrow(() => e.events.handlers.save_settings({size: 50, sort: null}));
});
