import { strict as assert } from "node:assert";
import { readFileSync } from "node:fs";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import path from "node:path";
import { pathToFileURL } from "node:url";

type ReplayPlan = {
  inputs: Record<string, string>;
  artifacts: { id: number; name: string }[];
};

// Run the pinned action's selector against a scripted artifact inventory.
const [root, planPath] = process.argv.slice(2);
assert.ok(root && planPath, "Expected the pinned action directory and artifact plan");
const { inputs, artifacts } = JSON.parse(readFileSync(planPath, "utf8")) as ReplayPlan;
const actionUrl = pathToFileURL(path.join(root, "download-artifact.ts")).href;
const constantsUrl = pathToFileURL(path.join(root, "constants.ts")).href;
const finished = Promise.withResolvers<void>();
const warnings: string[] = [];
const requested: number[] = [];
let failure: string | undefined;

Object.assign(globalThis, {
  selectionReplay: {
    core: {
      getInput: (name: string) => inputs[name] ?? "",
      getBooleanInput: (name: string) => inputs[name] === "true",
      debug() {},
      info() {},
      warning: (message: string) => warnings.push(message),
      setOutput: () => finished.resolve(),
      setFailed(message: string) {
        failure = message;
        finished.resolve();
      },
    },
    client: {
      async listArtifacts(options: { latest: boolean }) {
        assert.deepEqual(options, { latest: true });
        return { artifacts };
      },
      async downloadArtifact(id: number) {
        assert.ok(artifacts.some((item) => item.id === id));
        requested.push(id);
        return { digestMismatch: false };
      },
    },
  },
});

const simulatedModule = (source: string) => ({
  shortCircuit: true,
  url: `data:text/javascript,${encodeURIComponent(source)}`,
});
registerHooks({
  resolve(specifier, context, next) {
    if (context.parentURL === actionUrl) {
      if (specifier === "@actions/core") {
        return simulatedModule(`export const {debug, info, warning, getInput, getBooleanInput,
          setOutput, setFailed} = globalThis.selectionReplay.core;`);
      }
      if (specifier === "@actions/artifact") {
        return simulatedModule("export default globalThis.selectionReplay.client;");
      }
      if (specifier === "./constants.js") {
        return { shortCircuit: true, url: constantsUrl };
      }
    }
    return next(specifier, context);
  },
  load(url, context, next) {
    if (url === actionUrl || url === constantsUrl) {
      return {
        shortCircuit: true,
        format: "module",
        source: stripTypeScriptTypes(readFileSync(new URL(url), "utf8"), { mode: "transform" }),
      };
    }
    return next(url, context);
  },
});

await import(actionUrl);
await finished.promise;
console.log(JSON.stringify({ failure, warnings, requested }));
