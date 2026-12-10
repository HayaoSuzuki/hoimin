import { strict as assert } from 'node:assert';
import { readFileSync } from 'node:fs';
import { registerHooks, stripTypeScriptTypes } from 'node:module';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

// Run the pinned action's selector against a scripted artifact inventory.
const [root, planPath] = process.argv.slice(2);
const { inputs, artifacts } = JSON.parse(readFileSync(planPath, 'utf8'));
const actionUrl = pathToFileURL(path.join(root, 'download-artifact.ts')).href;
const constantsUrl = pathToFileURL(path.join(root, 'constants.ts')).href;
const finished = Promise.withResolvers();
const warnings = [];
const requested = [];
let failure;

globalThis.selectionReplay = {
  core: {
    getInput: (name) => inputs[name] ?? '',
    getBooleanInput: (name) => inputs[name] === 'true',
    debug() {},
    info() {},
    warning: (message) => warnings.push(message),
    setOutput: () => finished.resolve(),
    setFailed(message) {
      failure = message;
      finished.resolve();
    },
  },
  client: {
    async listArtifacts(options) {
      assert.deepEqual(options, { latest: true });
      return { artifacts };
    },
    async downloadArtifact(id) {
      assert.ok(artifacts.some((item) => item.id === id));
      requested.push(id);
      return { digestMismatch: false };
    },
  },
};

const simulatedModule = (source) => ({
  shortCircuit: true, url: `data:text/javascript,${encodeURIComponent(source)}`,
});
registerHooks({
  resolve(specifier, context, next) {
    if (context.parentURL === actionUrl) {
      if (specifier === '@actions/core') {
        return simulatedModule(`export const {debug, info, warning, getInput, getBooleanInput,
          setOutput, setFailed} = globalThis.selectionReplay.core;`);
      }
      if (specifier === '@actions/artifact') {
        return simulatedModule('export default globalThis.selectionReplay.client;');
      }
      if (specifier === './constants.js') {
        return { shortCircuit: true, url: constantsUrl };
      }
    }
    return next(specifier, context);
  },
  load(url, context, next) {
    if (url === actionUrl || url === constantsUrl) {
      return {
        shortCircuit: true, format: 'module',
        source: stripTypeScriptTypes(readFileSync(new URL(url), 'utf8'), { mode: 'transform' }),
      };
    }
    return next(url, context);
  },
});

await import(actionUrl);
await finished.promise;
console.log(JSON.stringify({ failure, warnings, requested }));
