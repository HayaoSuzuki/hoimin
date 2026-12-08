import { strict as assert } from 'node:assert';
import { createHash } from 'node:crypto';
import { readFileSync, unlinkSync, writeFileSync } from 'node:fs';
import { registerHooks, stripTypeScriptTypes } from 'node:module';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const [root, zipPath, loss, removed] = process.argv.slice(2);
const sourceRoot = pathToFileURL(path.join(root, 'src') + path.sep).href;
const actionUrl = new URL('upload/upload-artifact.ts', sourceRoot).href;
const uploadRoot = pathToFileURL(path.join(
  root, 'node_modules/@actions/artifact/lib/internal/upload',
) + path.sep).href;
const sdkUrl = new URL('upload-artifact.js', uploadRoot).href;
const removedPath = path.resolve('dist', removed);
const inputs = { name: 'local-wheels', path: 'dist/*', 'if-no-files-found': 'error',
  'retention-days': '7', 'compression-level': '6' };
const outputs = {};
const warnings = [];
const calls = [];
let selected = [];
let failure;
let stored;

globalThis.artifactUploadReplay = {
  core: {
    getInput(name) { return inputs[name] ?? ''; },
    getBooleanInput(name) {
      assert.ok(['archive', 'overwrite', 'include-hidden-files'].includes(name));
      return name === 'archive';
    },
    debug() {},
    info() {},
    error() {},
    warning(message) { warnings.push(message); },
    setOutput(name, value) { outputs[name] = value; },
    setFailed(message) { failure = message; },
  },
  artifactClient: {
    async uploadArtifact(name, files, rootDirectory, options) {
      assert.equal(rootDirectory, path.resolve('dist'));
      selected = files.map(file => path.basename(file)).sort();
      if (loss === 'before_specification') unlinkSync(removedPath);
      const { uploadArtifact } = await import(sdkUrl);
      return uploadArtifact(name, files, rootDirectory, options);
    },
  },
  internalArtifactTwirpClient() {
    return {
      async CreateArtifact(request) {
        assert.equal(request.name, 'local-wheels');
        calls.push('create');
        if (loss === 'after_specification') unlinkSync(removedPath);
        return { ok: true, signedUploadUrl: 'https://artifact-fixture.invalid/local-wheels.zip' };
      },
      async FinalizeArtifact(request) {
        assert.equal(request.name, 'local-wheels');
        assert.equal(request.size, String(stored.uploadSize));
        assert.equal(request.hash.value, `sha256:${stored.sha256Hash}`);
        calls.push('finalize');
        return { ok: true, artifactId: '1' };
      },
    };
  },
  async uploadToBlobStorage(url, stream, contentType) {
    assert.equal(url, 'https://artifact-fixture.invalid/local-wheels.zip');
    assert.equal(contentType, 'application/zip');
    calls.push('write');
    const chunks = [];
    for await (const chunk of stream) chunks.push(chunk);
    const archive = Buffer.concat(chunks);
    writeFileSync(zipPath, archive);
    stored = { uploadSize: archive.length, sha256Hash: createHash('sha256').update(archive).digest('hex') };
    return stored;
  },
};

const simulatedModule = (source) => ({
  shortCircuit: true, url: `data:text/javascript,${encodeURIComponent(source)}`,
});
registerHooks({
  resolve(specifier, context, next) {
    const parent = context.parentURL ?? '';
    if (parent.startsWith(sourceRoot) || parent.startsWith(uploadRoot)) {
      if (specifier === '@actions/core') {
        return simulatedModule(`export const {debug, info, error, warning, getInput, getBooleanInput,
          setOutput, setFailed} = globalThis.artifactUploadReplay.core;`);
      }
    }
    if (parent.startsWith(sourceRoot)) {
      if (specifier === '@actions/artifact') {
        return simulatedModule(`export default globalThis.artifactUploadReplay.artifactClient;
          export class ArtifactNotFoundError extends Error {}; export const UploadArtifactOptions = undefined;`);
      }
      if (specifier === '@actions/github') {
        return simulatedModule(`export const context = {
          repo: {owner: 'fixture', repo: 'hoimin'}, serverUrl: 'https://github.invalid', runId: 1};`);
      }
      if (specifier === './upload-inputs.js') {
        return simulatedModule('export const UploadInputs = undefined;');
      }
      if (specifier.startsWith('.') && specifier.endsWith('.js')) {
        return { shortCircuit: true, url: new URL(specifier.replace(/\.js$/, '.ts'), parent).href };
      }
    }
    if (parent === sdkUrl) {
      if (specifier === '../shared/artifact-twirp-client.js') {
        return simulatedModule(`export const internalArtifactTwirpClient =
          globalThis.artifactUploadReplay.internalArtifactTwirpClient;`);
      }
      if (specifier === '../shared/util.js') {
        return simulatedModule('export const getBackendIdsFromToken = () => ({});');
      }
      if (specifier === './blob-upload.js') {
        return simulatedModule('export const uploadToBlobStorage = globalThis.artifactUploadReplay.uploadToBlobStorage;');
      }
    }
    return next(specifier, context);
  },
  load(url, context, next) {
    if (url.startsWith(sourceRoot) && url.endsWith('.ts')) {
      return {
        shortCircuit: true, format: 'module',
        source: stripTypeScriptTypes(readFileSync(new URL(url), 'utf8'), { mode: 'transform' }),
      };
    }
    return next(url, context);
  },
});

const { run } = await import(actionUrl);
try {
  await run();
} catch (error) {
  failure = error.message;
}
console.log(JSON.stringify({ failure, selected, calls, outputs, warnings }));
