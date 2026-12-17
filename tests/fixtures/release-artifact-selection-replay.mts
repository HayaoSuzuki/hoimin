import { strict as assert } from "node:assert";
import path from "node:path";
import { pathToFileURL } from "node:url";
import process from "node:process";
import { readFile } from "node:fs/promises";
import { registerHooks } from "node:module";
import replay from "#artifact-replay";

interface Artifact {
  readonly id: number;
  readonly name: string;
}

interface ReplayPlan {
  readonly artifacts: readonly Artifact[];
  readonly inputs: Readonly<Record<string, string>>;
}

function isArtifact(value: unknown): value is Artifact {
  return (
    typeof value === "object" &&
    value !== null &&
    "id" in value &&
    typeof value.id === "number" &&
    "name" in value &&
    typeof value.name === "string"
  );
}

function isReplayPlan(value: unknown): value is ReplayPlan {
  return (
    typeof value === "object" &&
    value !== null &&
    "artifacts" in value &&
    Array.isArray(value.artifacts) &&
    value.artifacts.every(isArtifact) &&
    "inputs" in value &&
    typeof value.inputs === "object" &&
    value.inputs !== null &&
    !Array.isArray(value.inputs) &&
    Object.values(value.inputs).every((input) => typeof input === "string")
  );
}

interface ReplayResult {
  failure?: string;
  readonly requested: number[];
  readonly warnings: string[];
}

// Run the pinned action's selector against a scripted artifact inventory.
const firstArgument = 2;
const [root, planPath] = process.argv.slice(firstArgument);
assert.ok(
  typeof root === "string" && typeof planPath === "string",
  "Expected the action directory and plan",
);
const plan: unknown = JSON.parse(await readFile(planPath, "utf8"));
assert.ok(isReplayPlan(plan), "Invalid artifact plan");
const { artifacts, inputs } = plan;
const actionUrl = pathToFileURL(path.join(root, "download-artifact.ts")).href;
const constantsUrl = pathToFileURL(path.join(root, "constants.ts")).href;
const finished = Promise.withResolvers<boolean>();
const result: ReplayResult = { requested: [], warnings: [] };

Object.assign(globalThis, {
  selectionReplay: {
    client: {
      downloadArtifact(id: number) {
        assert.ok(artifacts.some((item) => item.id === id));
        result.requested.push(id);
        return { digestMismatch: false };
      },
      getArtifact(name: string) {
        return { artifact: artifacts.find((item) => item.name === name) };
      },
      listArtifacts(options: { readonly latest: boolean }) {
        assert.deepEqual(options, { latest: true });
        return { artifacts };
      },
    },
    core: {
      debug() {
        // Keep stdout reserved for the observation consumed by the replay.
      },
      getBooleanInput: (name: string) => inputs[name] === "true",
      getInput: (name: string) => inputs[name] ?? "",
      info() {
        // Keep stdout reserved for the observation consumed by the replay.
      },
      setFailed(message: string) {
        result.failure = message;
        finished.resolve(false);
      },
      setOutput() {
        finished.resolve(true);
      },
      warning: (message: string) => result.warnings.push(message),
    },
  },
});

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
    if (context.parentURL === actionUrl) {
      if (specifier === "@actions/core") {
        return replay.simulate(`export const {debug, info, warning, getInput, getBooleanInput,
          setOutput, setFailed} = globalThis.selectionReplay.core;`);
      }
      if (specifier === "@actions/artifact") {
        return replay.simulate("export default globalThis.selectionReplay.client;");
      }
      if (specifier === "./constants.js") {
        return { shortCircuit: true, url: constantsUrl };
      }
    }
    return next(specifier, context);
  },
});

await import(actionUrl);
assert.equal(await finished.promise, !("failure" in result));
process.stdout.write(`${JSON.stringify(result)}\n`);
