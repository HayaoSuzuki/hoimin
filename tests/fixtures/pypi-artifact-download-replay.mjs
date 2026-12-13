import { strict as assert } from 'node:assert';
import { createHash } from 'node:crypto';
import { readFileSync, readdirSync } from 'node:fs';
import { registerHooks, stripTypeScriptTypes } from 'node:module';
import path from 'node:path';
import { Readable } from 'node:stream';
import { pathToFileURL } from 'node:url';

// Run the pinned download action and SDK with local artifact metadata and bytes.
const [root, archivePath, destination, digestStatus, mode] = process.argv.slice(2);
const raw = mode === "raw";
const actionUrl = pathToFileURL(path.join(root, 'download-artifact.ts')).href;
const constantsUrl = pathToFileURL(path.join(root, 'constants.ts')).href;
const sdkUrl = pathToFileURL(path.join(
  root, 'node_modules/@actions/artifact/lib/internal/download/download-artifact.js',
)).href;
const archive = digestStatus === 'not_found' ? undefined : readFileSync(archivePath);
const digest = archive && `sha256:${createHash('sha256').update(archive).digest('hex')}`;
const artifact = {
  id: 1,
  name: 'local-wheels',
  size: archive?.length,
  digest: digestStatus === 'mismatches'
    ? `sha256:${'0'.repeat(64)}`
    : digestStatus === 'matches' ? digest : undefined,
};
const downloadUrl = 'https://artifact-fixture.invalid/local-wheels.zip';
const inputs = {
  ...(raw ? { 'artifact-ids': String(artifact.id) } : { name: artifact.name }),
  path: destination,
};
const outputs = {};
const finished = Promise.withResolvers();
let failure;
let requested = 0;

globalThis.artifactReplay = {
  core: {
    getInput(name) {
      return inputs[name] ?? '';
    },
    getBooleanInput(name) {
      assert.ok(['merge-multiple', 'skip-decompress'].includes(name));
      return raw && name === 'skip-decompress';
    },
    debug() {},
    info() {},
    warning() {},
    setOutput(name, value) {
      outputs[name] = value;
      finished.resolve();
    },
    setFailed(message) {
      failure = message;
      finished.resolve();
    },
  },
  artifactClient: {
    async listArtifacts(options) {
      assert.deepEqual(options, { latest: true });
      return { artifacts: archive ? [artifact] : [] };
    },
    async getArtifact(name, options) {
      assert.equal(name, artifact.name);
      assert.deepEqual(options, {});
      return { artifact: archive ? artifact : undefined };
    },
    async downloadArtifact(id, options) {
      assert.equal(id, artifact.id);
      const { downloadArtifactInternal } = await import(sdkUrl);
      return downloadArtifactInternal(id, options);
    },
  },
  internalArtifactTwirpClient() {
    return {
      async ListArtifacts() {
        return { artifacts: [artifact] };
      },
      async GetSignedArtifactURL({ name }) {
        assert.equal(name, artifact.name);
        return { signedUrl: downloadUrl };
      },
    };
  },
  HttpClient: class {
    async get(url) {
      assert.equal(url, downloadUrl);
      assert.ok(archive);
      requested += 1;
      const message = Readable.from([archive]);
      message.statusCode = 200;
      message.headers = { 'content-type': 'application/zip' };
      return { message };
    }
  },
};

const simulatedModule = (source) => ({
  shortCircuit: true, url: `data:text/javascript,${encodeURIComponent(source)}`,
});
registerHooks({
  resolve(specifier, context, next) {
    if (context.parentURL === actionUrl || context.parentURL === sdkUrl) {
      if (specifier === '@actions/core') {
        return simulatedModule(`export const {debug, info, warning, getInput, getBooleanInput,
          setOutput, setFailed} = globalThis.artifactReplay.core;`);
      }
      if (specifier === '@actions/artifact') {
        return simulatedModule('export default globalThis.artifactReplay.artifactClient;');
      }
      if (specifier === './constants.js') {
        return { shortCircuit: true, url: constantsUrl };
      }
      if (specifier === '@actions/http-client') {
        return simulatedModule('export const HttpClient = globalThis.artifactReplay.HttpClient;');
      }
      if (specifier === '../shared/artifact-twirp-client.js') {
        return simulatedModule(`export const internalArtifactTwirpClient =
          globalThis.artifactReplay.internalArtifactTwirpClient;`);
      }
      if (specifier === '../shared/util.js') {
        return simulatedModule('export const getBackendIdsFromToken = () => ({});');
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
let files = [];
try {
  files = readdirSync(destination).sort();
} catch (error) {
  if (error.code !== 'ENOENT') throw error;
}
console.log(JSON.stringify({ failure, outputs, requested, files }));
