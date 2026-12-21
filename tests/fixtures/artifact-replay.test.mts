import { strict as assert } from "node:assert";
import replay from "#artifact-replay";

const moduleSource = replay.simulate(`
  enum Mode { Upload = "upload" }
  export function mode(): Mode { return Mode.Upload; }
`);
assert.equal(await replay.invoke(moduleSource.url, "mode", []), "upload");
assert.throws(() => replay.simulate("enum Mode {"));
