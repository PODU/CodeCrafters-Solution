"use strict";
// Members ordered by score, with ties broken by comparing the names.

/** Like Java's Double.compare: -0 sorts before 0. */
function compareScores(a, b) {
  if (a < b) {
    return -1;
  }
  if (a > b) {
    return 1;
  }
  if (a === 0 && b === 0) {
    return (Object.is(a, -0) ? 0 : 1) - (Object.is(b, -0) ? 0 : 1);
  }
  return 0;
}

function compareMembers(a, b) {
  const byScore = compareScores(a.score, b.score);
  if (byScore !== 0) {
    return byScore;
  }
  return a.name < b.name ? -1 : a.name > b.name ? 1 : 0;
}

class SortedSet {
  constructor() {
    // Two views of the same members: one to look up a score, one kept in order.
    this.scores = new Map();
    this.ordered = [];
  }

  /** Where member is, or would go, in the ordered list. */
  position(member) {
    let low = 0;
    let high = this.ordered.length;
    while (low < high) {
      const mid = (low + high) >>> 1;
      if (compareMembers(this.ordered[mid], member) < 0) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  /** True when the member is new, false when only its score changed. */
  add(name, score) {
    const previous = this.scores.get(name);
    this.scores.set(name, score);
    if (previous !== undefined) {
      this.ordered.splice(this.position({ score: previous, name }), 1);
    }
    const member = { score, name };
    this.ordered.splice(this.position(member), 0, member);
    return previous === undefined;
  }

  remove(name) {
    const score = this.scores.get(name);
    if (score === undefined) {
      return false;
    }
    this.scores.delete(name);
    this.ordered.splice(this.position({ score, name }), 1);
    return true;
  }

  score(name) {
    const score = this.scores.get(name);
    return score === undefined ? null : score;
  }

  /** Zero-based position, or null when the member isn't here. */
  rank(name) {
    const score = this.scores.get(name);
    return score === undefined ? null : this.position({ score, name });
  }

  get size() {
    return this.scores.size;
  }

  /** Names from position start to stop, both included. */
  range(start, stop) {
    return this.ordered.slice(start, stop + 1).map((member) => member.name);
  }
}

module.exports = { SortedSet };
