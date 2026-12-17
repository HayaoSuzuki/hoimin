import { readFile, readdir } from "node:fs/promises";
import { Readable } from "node:stream";
import { strict as assert } from "node:assert";
import { createHash } from "node:crypto";
import path from "node:path";
import { pathToFileURL } from "node:url";
import process from "node:process";
import { registerHooks } from "node:module";
import replay from "#artifact-replay";

const firstArgument = 2;
const [root, archivePath, destination, digestStatus, mode] = process.argv.slice(firstArgument);
assert.ok(
  typeof root === "string" &&
    typeof archivePath === "string" &&
    typeof destination === "string" &&
    typeof digestStatus === "string",
);
const raw = mode === "raw";
const actionUrl = pathToFileURL(path.join(root, "download-artifact.ts")).href;
const constantsUrl = pathToFileURL(path.join(root, "constants.ts")).href;
const sdkUrl = pathToFileURL(
  path.join(root, "node_modules/@actions/artifact/lib/internal/download/download-artifact.js"),
).href;
const downloadUrl = "https://artifact-fixture.invalid/local-wheels.zip";
const artifact: { id: number; name: string; size?: number; digest?: string } = {
  id: 1,
  name: "local-wheels",
};
const inventory: (typeof artifact)[] = [];
const inputs: Record<string, string> = { path: destination };
if (raw) {
  inputs["artifact-ids"] = String(artifact.id);
} else {
  inputs["name"] = artifact.name;
}
const outputs: Record<string, unknown> = {};
const result: {
  failure?: string;
  files: string[];
  readonly outputs: typeof outputs;
  requested: number;
} = { files: [], outputs, requested: 0 };
const finished = Promise.withResolvers<boolean>();

const payload: { bytes?: Uint8Array } = {};
if (digestStatus !== "not_found") {
  const bytes = await readFile(archivePath);
  payload.bytes = bytes;
  inventory.push(artifact);
  artifact.size = bytes.length;
  if (digestStatus === "matches") {
    artifact.digest = `sha256:${createHash("sha256").update(bytes).digest("hex")}`;
  }
  if (digestStatus === "mismatches") {
    const hexLength = 64;
    artifact.digest = `sha256:${"0".repeat(hexLength)}`;
  }
}
class HttpClient {
  private readonly bytes = payload.bytes;
  public get(url: string): { message: Readable } {
    assert.equal(url, downloadUrl);
    assert.ok(this.bytes);
    result.requested += 1;
    const message = Object.assign(Readable.from([this.bytes]), {
      headers: { "content-type": "application/zip" },
      statusCode: 200,
    });
    return { message };
  }
}
function quiet(): void {
  /* Reserve stdout for the replay result. */
}
const client = {
  async downloadArtifact(id: number, options: unknown): Promise<unknown> {
    assert.equal(id, artifact.id);
    const downloaded = await replay.invoke(sdkUrl, "downloadArtifactInternal", [id, options]);
    return downloaded;
  },
  getArtifact(name: string, options: unknown): { artifact: typeof artifact | undefined } {
    assert.equal(name, artifact.name);
    assert.deepEqual(options, {});
    const [found] = inventory;
    return { artifact: found };
  },
  listArtifacts(options: unknown): { artifacts: typeof inventory } {
    assert.deepEqual(options, { latest: true });
    return { artifacts: inventory };
  },
};
const core = {
  debug: quiet,
  getBooleanInput(name: string): boolean {
    assert.ok(["merge-multiple", "skip-decompress"].includes(name));
    return raw && name === "skip-decompress";
  },
  getInput: (name: string): string => inputs[name] ?? "",
  info: quiet,
  setFailed(message: string): void {
    result.failure = message;
    finished.resolve(false);
  },
  setOutput(name: string, value: unknown): void {
    outputs[name] = value;
    finished.resolve(true);
  },
  warning: quiet,
};
const twirp = {
  GetSignedArtifactURL({ name }: { readonly name: string }): { signedUrl: string } {
    assert.equal(name, artifact.name);
    return { signedUrl: downloadUrl };
  },
  ListArtifacts(): { artifacts: typeof inventory } {
    return { artifacts: [artifact] };
  },
};
Object.assign(globalThis, { artifactReplay: { HttpClient, client, core, twirp } });
const mocks = new Map([
  [
    "@actions/core",
    "export const {debug, info, warning, getInput, getBooleanInput, setOutput, setFailed} = globalThis.artifactReplay.core;",
  ],
  ["@actions/artifact", "export default globalThis.artifactReplay.client;"],
  ["@actions/http-client", "export const HttpClient = globalThis.artifactReplay.HttpClient;"],
  [
    "../shared/artifact-twirp-client.js",
    "export const internalArtifactTwirpClient = () => globalThis.artifactReplay.twirp;",
  ],
  ["../shared/util.js", "export const getBackendIdsFromToken = () => ({});"],
]);
registerHooks({
  // oxlint-disable-next-line typescript/prefer-readonly-parameter-types -- Forward Node's hook context to the next hook.
  load(url, context, next) {
    if (url === actionUrl || url === constantsUrl) {
      return replay.load(url);
    }
    return next(url, context);
  },
  // oxlint-disable-next-line typescript/prefer-readonly-parameter-types -- Forward Node's hook context to the next hook.
  resolve(specifier, context, next) {
    if (context.parentURL === actionUrl || context.parentURL === sdkUrl) {
      if (specifier === "./constants.js") {
        return { shortCircuit: true, url: constantsUrl };
      }
      const source = mocks.get(specifier);
      if (typeof source === "string") {
        return replay.simulate(source);
      }
    }
    return next(specifier, context);
  },
});
await import(actionUrl);
await finished.promise;
try {
  const files = await readdir(destination);
  result.files = files.toSorted();
} catch (error) {
  if (!(error instanceof Error && "code" in error && error.code === "ENOENT")) {
    throw error;
  }
}
process.stdout.write(`${JSON.stringify(result)}\n`);
