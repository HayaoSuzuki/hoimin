import { URL } from "node:url";
import { strict as assert } from "node:assert";
import { readFileSync } from "node:fs";
import { transformSync } from "oxc-transform";

// Node cannot erase the enums in the pinned artifact actions.
function compile(source: string): string {
  // oxlint-disable-next-line node/no-sync -- Node's synchronous load hook needs the transformed source immediately.
  const { code, errors } = transformSync("artifact.ts", source);
  assert.deepEqual(errors, []);
  return code;
}

function load(url: string): { format: "module"; shortCircuit: true; source: string } {
  // oxlint-disable-next-line node/no-sync -- Node's synchronous load hook must return the source immediately.
  const source = readFileSync(new URL(url), "utf8");
  return { format: "module", shortCircuit: true, source: compile(source) };
}

function simulate(source: string): { shortCircuit: true; url: string } {
  return { shortCircuit: true, url: `data:text/javascript,${encodeURIComponent(compile(source))}` };
}

function callable(value: unknown): value is (...args: readonly unknown[]) => unknown {
  return typeof value === "function";
}

async function invoke(url: string, name: string, args: readonly unknown[]): Promise<unknown> {
  const imported: unknown = await import(url);
  assert.ok(typeof imported === "object" && imported !== null && name in imported);
  const fn: unknown = Reflect.get(imported, name);
  assert.ok(callable(fn));
  const result: unknown = await fn(...args);
  return result;
}

const replay = { invoke, load, simulate };
// oxlint-disable-next-line import/no-default-export -- This helper has a single export and named exports are disabled.
export default replay;
