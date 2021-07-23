type Member = { score: number; name: string };

function compare(a: Member, b: Member): number {
  if (a.score !== b.score) {
    return a.score < b.score ? -1 : 1;
  }
  // Names are Latin-1 strings, so comparing chars compares the raw bytes.
  return a.name < b.name ? -1 : a.name > b.name ? 1 : 0;
}

/** Members ordered by score, with ties broken by name. */
export class SortedSet {
  // Two views of the same members: one to look up a score, one to keep the order.
  private readonly byName = new Map<string, number>();
  private readonly ordered: Member[] = [];

  /** True when the member is new, false when only its score changed. */
  add(name: string, score: number): boolean {
    const previous = this.byName.get(name);
    if (previous !== undefined) {
      this.ordered.splice(this.indexOf({ score: previous, name }), 1);
    }
    const member = { score, name };
    this.ordered.splice(this.indexOf(member), 0, member);
    this.byName.set(name, score);
    return previous === undefined;
  }

  remove(name: string): boolean {
    const score = this.byName.get(name);
    if (score === undefined) {
      return false;
    }
    this.ordered.splice(this.indexOf({ score, name }), 1);
    this.byName.delete(name);
    return true;
  }

  score(name: string): number | undefined {
    return this.byName.get(name);
  }

  /** Zero-based position, or undefined when the member isn't here. */
  rank(name: string): number | undefined {
    const score = this.byName.get(name);
    return score === undefined ? undefined : this.indexOf({ score, name });
  }

  get size(): number {
    return this.byName.size;
  }

  /** Names from position start to stop, both included. */
  range(start: number, stop: number): string[] {
    return this.ordered.slice(start, stop + 1).map((member) => member.name);
  }

  entries(): IterableIterator<[string, number]> {
    return this.byName.entries();
  }

  /** Where the member is, or would go: the first position not ordered before it. */
  private indexOf(member: Member): number {
    let low = 0;
    let high = this.ordered.length;
    while (low < high) {
      const middle = (low + high) >>> 1;
      if (compare(this.ordered[middle]!, member) < 0) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }
}
