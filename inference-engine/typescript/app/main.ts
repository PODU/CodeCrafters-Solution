import { readFileSync } from "node:fs";
import { Model, type Config, type LayerCache } from "./model.ts";
import { loadTensors } from "./safetensors.ts";
import { argmax, sampleToken } from "./sampling.ts";

function readJSON<T>(path: string): T {
  return JSON.parse(readFileSync(path, "utf8")) as T;
}

/** Typed arrays don't stringify as JSON arrays, so turn them into plain ones. */
function emit(value: unknown): void {
  console.log(
    JSON.stringify(value, (_key, v) =>
      ArrayBuffer.isView(v) && !(v instanceof DataView) ? Array.from(v as Float64Array) : v,
    ),
  );
}

function fail(message: string): never {
  console.error(message);
  process.exit(1);
}

function inspect(path: string): void {
  const tensors = loadTensors(path);
  const names = [...tensors.keys()].sort();
  emit(
    names.map((name) => {
      const t = tensors.get(name)!;
      return { name, dtype: t.dtype, shape: t.shape, first: t.values.subarray(0, 4) };
    }),
  );
}

function readRandom(count: number): number[] {
  const numbers = readFileSync(0, "utf8").split(/\s+/).filter(Boolean).map(Number);
  if (numbers.length < count) fail(`expected ${count} random numbers on stdin, got ${numbers.length}`);
  return numbers;
}

function main(): void {
  // You can use print statements as follows for debugging, they'll be visible when running tests.
  console.error("Logs from your program will appear here!");

  const [command, ...args] = process.argv.slice(2);
  if (!command || args.length === 0) fail("usage: your_program.sh <command> [<args>...]");
  const arg = (i: number): string => args[i] ?? fail(`${command} needs more arguments`);

  switch (command) {
    case "inspect":
      inspect(arg(0));
      break;
    case "embed": {
      const model = new Model(loadTensors(arg(0)));
      emit(model.embed(readJSON<number[]>(arg(1))));
      break;
    }
    case "attn":
    case "block": {
      const model = new Model(loadTensors(arg(0)), readJSON<Config>(arg(1)));
      const layer = Number.parseInt(arg(2), 10);
      const rows = readJSON<number[][]>(arg(3)).map((r) => Float64Array.from(r));
      const cache: LayerCache = { keys: [], values: [] };
      emit(command === "attn" ? model.attention(layer, rows, cache) : model.block(layer, rows, cache));
      break;
    }
    case "logits": {
      const model = new Model(loadTensors(arg(0)), readJSON<Config>(arg(1)));
      emit(model.logits(readJSON<number[]>(arg(2))));
      break;
    }
    case "generate": {
      const model = new Model(loadTensors(arg(0)), readJSON<Config>(arg(1)));
      const ids = readJSON<number[]>(arg(2));
      const spec = readJSON<{ count: number; temperature?: number; top_p?: number }>(arg(3));
      let pick = (_step: number, logits: Float64Array) => argmax(logits);
      if (spec.temperature !== undefined) {
        const random = readRandom(spec.count);
        const temperature = spec.temperature;
        const topP = spec.top_p ?? 1;
        pick = (step, logits) =>
          temperature <= 0 ? argmax(logits) : sampleToken(logits, temperature, topP, random[step]!);
      }
      emit(model.generate(ids, spec.count, pick));
      break;
    }
    default:
      fail(`Unknown command ${command}`);
  }
}

main();
