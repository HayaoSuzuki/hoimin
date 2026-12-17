import { URL, pathToFileURL } from "node:url";
import { unlink, writeFile } from "node:fs/promises";
import { Buffer } from "node:buffer";
import { strict as assert } from "node:assert";
import { createHash } from "node:crypto";
import path from "node:path";
import process from "node:process";
import { registerHooks } from "node:module";
import replay from "#artifact-replay";

const firstArgument = 2;
const [root, zipPath, loss, removed] = process.argv.slice(firstArgument);
assert.ok(
  typeof root === "string" &&
    typeof zipPath === "string" &&
    typeof loss === "string" &&
    typeof removed === "string",
);
const sourceRoot = pathToFileURL(path.join(root, "src") + path.sep).href;
const actionUrl = new URL("upload/upload-artifact.ts", sourceRoot).href;
const uploadRoot = pathToFileURL(
  path.join(root, "node_modules/@actions/artifact/lib/internal/upload") + path.sep,
).href;
const sdkUrl = new URL("upload-artifact.js", uploadRoot).href;
const removedPath = path.resolve("dist", removed);
const inputs: Readonly<Record<string, string>> = {
  "compression-level": "6",
  "if-no-files-found": "error",
  name: "local-wheels",
  path: "dist/*",
  "retention-days": "7",
};
interface Observation {
  readonly calls: string[];
  failure?: string;
  readonly outputs: Record<string, unknown>;
  selected: string[];
  readonly warnings: string[];
}
const result: Observation = { calls: [], outputs: {}, selected: [], warnings: [] };
const storage: { stored?: { readonly sha256Hash: string; readonly uploadSize: number } } = {};
function quiet(): void {
  /* Reserve stdout for the replay result. */
}
const core = {
  debug: quiet,
  error: quiet,
  getBooleanInput(name: string): boolean {
    assert.ok(["archive", "overwrite", "include-hidden-files"].includes(name));
    return name === "archive";
  },
  getInput: (name: string): string => inputs[name] ?? "",
  info: quiet,
  setFailed(message: string): void {
    result.failure = message;
  },
  setOutput(name: string, value: unknown): void {
    result.outputs[name] = value;
  },
  warning(message: string): void {
    result.warnings.push(message);
  },
};
const client = {
  async uploadArtifact(
    ...args: readonly [string, readonly string[], string, unknown]
  ): Promise<unknown> {
    const [, files, rootDirectory] = args;
    assert.equal(rootDirectory, path.resolve("dist"));
    result.selected = files.map((file) => path.basename(file)).toSorted();
    if (loss === "before_specification") {
      await unlink(removedPath);
    }
    return replay.invoke(sdkUrl, "uploadArtifact", args);
  },
};
const twirp = {
  async CreateArtifact(request: {
    readonly name: string;
  }): Promise<{ ok: boolean; signedUploadUrl: string }> {
    assert.equal(request.name, "local-wheels");
    result.calls.push("create");
    if (loss === "after_specification") {
      await unlink(removedPath);
    }
    return { ok: true, signedUploadUrl: "https://artifact-fixture.invalid/local-wheels.zip" };
  },
  FinalizeArtifact(request: {
    readonly name: string;
    readonly size: string;
    readonly hash: { readonly value: string };
  }): { artifactId: string; ok: boolean } {
    assert.equal(request.name, "local-wheels");
    assert.ok(storage.stored);
    assert.equal(request.size, String(storage.stored.uploadSize));
    assert.equal(request.hash.value, `sha256:${storage.stored.sha256Hash}`);
    result.calls.push("finalize");
    return { artifactId: "1", ok: true };
  },
};
const upload = {
  async uploadToBlobStorage(
    url: string,
    stream: Readonly<AsyncIterable<Uint8Array>>,
    contentType: string,
  ): Promise<{ sha256Hash: string; uploadSize: number }> {
    assert.equal(url, "https://artifact-fixture.invalid/local-wheels.zip");
    assert.equal(contentType, "application/zip");
    result.calls.push("write");
    const chunks: Uint8Array[] = [];
    for await (const chunk of stream) {
      chunks.push(chunk);
    }
    const archive = Buffer.concat(chunks);
    await writeFile(zipPath, archive);
    storage.stored = {
      sha256Hash: createHash("sha256").update(archive).digest("hex"),
      uploadSize: archive.length,
    };
    return storage.stored;
  },
};
Object.assign(globalThis, { artifactUploadReplay: { client, core, twirp, upload } });
const coreSource =
  "export const {debug, info, error, warning, getInput, getBooleanInput, setOutput, setFailed} = globalThis.artifactUploadReplay.core;";
const actionMocks = new Map([
  ["@actions/core", coreSource],
  [
    "@actions/artifact",
    "export default globalThis.artifactUploadReplay.client; export class ArtifactNotFoundError extends Error {}",
  ],
  [
    "@actions/github",
    "export const context = {repo:{owner:'fixture',repo:'hoimin'},serverUrl:'https://github.invalid',runId:1};",
  ],
]);
const sdkMocks = new Map([
  ["@actions/core", coreSource],
  [
    "../shared/artifact-twirp-client.js",
    "export const internalArtifactTwirpClient = () => globalThis.artifactUploadReplay.twirp;",
  ],
  ["../shared/util.js", "export const getBackendIdsFromToken = () => ({});"],
  [
    "./blob-upload.js",
    "export const {uploadToBlobStorage} = globalThis.artifactUploadReplay.upload;",
  ],
]);
function mockSource(parent: string, specifier: string): string {
  if (parent.startsWith(sourceRoot)) {
    return actionMocks.get(specifier) ?? "";
  }
  if (parent === sdkUrl || (parent.startsWith(uploadRoot) && specifier === "@actions/core")) {
    return sdkMocks.get(specifier) ?? "";
  }
  return "";
}
registerHooks({
  // oxlint-disable-next-line typescript/prefer-readonly-parameter-types -- Forward Node's hook context to the next hook.
  load(url, context, next) {
    if (url.startsWith(sourceRoot) && url.endsWith(".ts")) {
      return replay.load(url);
    }
    return next(url, context);
  },
  // oxlint-disable-next-line typescript/prefer-readonly-parameter-types -- Forward Node's hook context to the next hook.
  resolve(specifier, context, next) {
    const parent = context.parentURL ?? "";
    const source = mockSource(parent, specifier);
    if (source !== "") {
      return replay.simulate(source);
    }
    if (parent.startsWith(sourceRoot) && specifier.startsWith(".") && specifier.endsWith(".js")) {
      return { shortCircuit: true, url: new URL(specifier.replace(/\.js$/u, ".ts"), parent).href };
    }
    return next(specifier, context);
  },
});
try {
  await replay.invoke(actionUrl, "run", []);
} catch (error) {
  assert.ok(error instanceof Error);
  result.failure = error.message;
}
process.stdout.write(`${JSON.stringify(result)}\n`);
