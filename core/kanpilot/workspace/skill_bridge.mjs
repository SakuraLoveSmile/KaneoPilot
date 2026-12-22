// Skill bridge for the manual-track collector (protocol §5.35.8). Read-only.
//
// stdin:  {skill: <skill folder>, ops: [{op: "gate", dir} | {op: "resume", dir} | {op: "prompt", name, args}]}
// stdout: {loaded: {gate, prompts, resume}, error?: <load error message>, results: [{ok} | {error} | {skipped}]}
//
// Calls only the functions flow-board calls: gate.gateState + gate.designReviews,
// workflow.resume and prompts.<name>. Never runs gate.mjs's command-line main, which
// records ledger events when the gate opens. NaN, ±Infinity and undefined inside arrays
// travel as {"$js": "NaN" | "Infinity" | "-Infinity" | "undefined"} both ways, so the
// collector keeps JavaScript semantics such as `NaN ?? x`.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const CONSTANTS = { NaN: NaN, Infinity: Infinity, "-Infinity": -Infinity, undefined: undefined };

function revive(_key, value) {
  if (value && typeof value === "object" && !Array.isArray(value)) {
    const keys = Object.keys(value);
    if (keys.length === 1 && keys[0] === "$js" && Object.hasOwn(CONSTANTS, value.$js)) return CONSTANTS[value.$js];
  }
  return value;
}

function encode(_key, value) {
  if (typeof value === "number" && !Number.isFinite(value)) {
    return { $js: Number.isNaN(value) ? "NaN" : value > 0 ? "Infinity" : "-Infinity" };
  }
  if (value === undefined && Array.isArray(this)) return { $js: "undefined" };
  return value;
}

const message = (e) => String(e && typeof e === "object" && "message" in e ? e.message : e);

async function load(folder) {
  try {
    const [gate, prompts] = await Promise.all(["gate.mjs", "prompts.mjs"].map((name) => import(pathToFileURL(join(folder, "scripts", name)).href)));
    const workflow = await import(pathToFileURL(join(folder, "scripts/workflow.mjs")).href).catch(() => null);
    return { gate, prompts, workflow };
  } catch (e) {
    return { error: message(e) };
  }
}

const input = JSON.parse(readFileSync(0, "utf8"), revive);
const skill = await load(input.skill);
const results = [];
for (const op of input.ops ?? []) {
  try {
    if (op.op === "gate") {
      if (!skill.gate) results.push({ skipped: true });
      else results.push({ ok: { ...skill.gate.gateState(op.dir), reviews: skill.gate.designReviews(op.dir) } });
    } else if (op.op === "resume") {
      if (!skill.workflow?.resume) results.push({ skipped: true });
      else results.push({ ok: skill.workflow.resume(op.dir) });
    } else if (op.op === "prompt") {
      const fn = skill.prompts?.[op.name];
      if (typeof fn !== "function") throw new Error(`prompts.mjs has no ${op.name}`);
      results.push({ ok: fn(op.args ?? {}) });
    } else {
      throw new Error(`unknown op ${op.op}`);
    }
  } catch (e) {
    results.push({ error: message(e) });
  }
}
const loaded = { gate: Boolean(skill.gate), prompts: Boolean(skill.prompts), resume: Boolean(skill.workflow?.resume) };
process.stdout.write(JSON.stringify({ loaded, ...(skill.error === undefined ? {} : { error: skill.error }), results }, encode));
