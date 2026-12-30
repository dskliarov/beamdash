const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const script = fs.readFileSync('priv/static/assets/module_editor.js', 'utf8');

// mounted() loads CodeMirror lazily and creates the editor in a later tick.
const flush = () => new Promise((resolve) => setImmediate(resolve));

async function setup(storage = new Map()) {
  const events = [];
  const input = { value: 'original', dispatchEvent: (event) => events.push(event.type), form: { requestSubmit() { events.push('submit'); } } };
  const host = {};
  const classes = new Set();
  let api;
  const context = {
    Event: class { constructor(type) { this.type = type; } },
    localStorage: { getItem: (key) => storage.get(key), setItem: (key, value) => storage.set(key, value) },
    ResizeObserver: class { constructor(fn) { context.resize = fn; } observe() {} disconnect() { context.disconnected = true; } },
    BeamCodeMirror: { createEditor(_, options) {
      api = { value: options.doc, language: options.language, options,
        getValue() { return this.value; },
        setValue(value) { this.value = value; }, setLanguage(value) { this.language = value; },
        requestMeasure() {}, destroy() { this.destroyed = true; },
        type(value) { this.value = value; options.onChange(value); } };
      return api;
    } }
  };
  vm.runInNewContext(script, context);
  const hook = { ...context.BeamModuleEditor, el: {
    dataset: { language: 'elixir', revision: '1' }, style: {},
    classList: { add: (name) => classes.add(name), remove: (name) => classes.delete(name) },
    querySelector: (selector) => selector === 'textarea' ? input : host,
  } };
  hook.mounted();
  await flush();
  return { hook, input, host, get api() { return api; }, context, classes, events };
}

test('edits update the form, while stale server echoes cannot replace newer typing', async () => {
  const e = await setup();
  assert.ok(e.classes.has('is-codemirror'));
  e.api.type('newest draft');
  assert.equal(e.input.value, 'newest draft');
  assert.deepEqual(e.events, ['input']);
  e.input.value = 'old server echo';
  e.hook.updated();
  assert.equal(e.api.value, 'newest draft');
  assert.equal(e.input.value, 'newest draft');
  e.api.options.onSubmit();
  assert.equal(e.events.at(-1), 'submit');
});

test('clear/discard revisions replace the document and language changes reconfigure it', async () => {
  const e = await setup();
  e.api.type('draft');
  e.input.value = '';
  e.hook.el.dataset.revision = '2';
  e.hook.updated();
  assert.equal(e.api.value, '');
  e.input.value = 'original';
  e.hook.el.dataset.revision = '3';
  e.hook.el.dataset.language = 'erlang';
  e.hook.updated();
  assert.equal(e.api.value, 'original');
  assert.equal(e.api.language, 'erlang');
  assert.equal(e.events.length, 1);
});

test('resized height survives patches and remounts, and the editor is destroyed', async () => {
  const storage = new Map();
  const e = await setup(storage);
  e.hook.el.style.height = '720px';
  e.context.resize();
  e.hook.beforeUpdate();
  e.hook.el.style.height = '';
  e.hook.updated();
  assert.equal(e.hook.el.style.height, '720px');
  e.hook.destroyed();
  assert.ok(e.api.destroyed);
  assert.ok(e.context.disconnected);
  assert.equal((await setup(storage)).hook.el.style.height, '720px');
});

test('an element removed before CodeMirror finishes loading never gets an editor', async () => {
  let created = 0;
  const context = {
    Event: class {},
    localStorage: { getItem: () => null, setItem() {} },
    ResizeObserver: class { observe() {} disconnect() {} },
    BeamCodeMirror: { createEditor() { created += 1; return { requestMeasure() {}, destroy() {} }; } }
  };
  vm.runInNewContext(script, context);
  const input = { value: '', dispatchEvent() {} };
  const hook = { ...context.BeamModuleEditor, el: {
    dataset: { language: 'elixir', revision: '1' }, style: {},
    classList: { add() {}, remove() {} },
    querySelector: (selector) => selector === 'textarea' ? input : {},
  } };
  hook.mounted();
  hook.destroyed();
  await flush();
  assert.equal(created, 0);
});
