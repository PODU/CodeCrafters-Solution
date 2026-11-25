import { softmax } from "./model.ts";

/** The id with the highest score, the lower id on a tie. */
export function argmax(logits: ArrayLike<number>): number {
  let best = 0;
  for (let i = 1; i < logits.length; i++) if (logits[i]! > logits[best]!) best = i;
  return best;
}

export function sampleToken(
  logits: ArrayLike<number>,
  temperature: number,
  topP: number,
  r: number,
): number {
  const scaled = new Float64Array(logits.length);
  for (let i = 0; i < logits.length; i++) scaled[i] = logits[i]! / temperature;
  const probs = softmax(scaled);
  // Array.prototype.sort is stable, and the id tiebreak makes it explicit.
  const order = Array.from(probs.keys()).sort((a, b) => probs[b]! - probs[a]! || a - b);

  const kept: number[] = [];
  let mass = 0;
  for (const id of order) {
    kept.push(id);
    mass += probs[id]!;
    if (mass >= topP) break;
  }
  let keptMass = 0;
  for (const id of kept) keptMass += probs[id]!;
  let total = 0;
  for (const id of kept) {
    total += probs[id]! / keptMass;
    if (total > r) return id;
  }
  return kept[kept.length - 1]!;
}
