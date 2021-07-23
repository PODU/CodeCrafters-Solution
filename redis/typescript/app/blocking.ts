import type { Client } from "./client.ts";

/**
 * What a blocking command returns when it can't answer yet. `attempt` is tried
 * again after every command that might have changed something, and gives the
 * reply once it can. `timedOut` gives the reply for when time runs out.
 */
export class Blocked {
  readonly attempt: () => Buffer | null;
  readonly timedOut: () => Buffer;
  /** Null means wait forever. */
  readonly timeoutMs: number | null;
  /** The keys this is waiting on, so BLPOP can tell who was in line first. */
  readonly keys: readonly string[];

  constructor(
    attempt: () => Buffer | null,
    timedOut: () => Buffer,
    timeoutMs: number | null,
    keys: readonly string[] = [],
  ) {
    this.attempt = attempt;
    this.timedOut = timedOut;
    this.timeoutMs = timeoutMs;
    this.keys = keys;
  }
}

type Waiter = {
  client: Client;
  blocked: Blocked;
  done: (reply: Buffer) => void;
  timer: ReturnType<typeof setTimeout> | undefined;
};

// setTimeout can't wait longer than this; anything longer fires right away.
const LONGEST_TIMER = 0x7fffffff;

/**
 * Clients parked in a blocking command, oldest first. Being single-threaded,
 * we just re-check them after each command instead of using locks and signals.
 */
export class Waiters {
  private waiters: Waiter[] = [];
  private waking = false;
  private onError: (error: unknown) => Buffer;

  constructor(onError: (error: unknown) => Buffer) {
    this.onError = onError;
  }

  park(client: Client, blocked: Blocked, done: (reply: Buffer) => void): void {
    const waiter: Waiter = { client, blocked, done, timer: undefined };
    if (blocked.timeoutMs !== null) {
      waiter.timer = setTimeout(() => {
        if (this.remove(waiter)) {
          waiter.done(blocked.timedOut());
          this.wake();
        }
      }, Math.min(Math.max(blocked.timeoutMs, 0), LONGEST_TIMER));
    }
    this.waiters.push(waiter);
  }

  /** Whether anyone is already waiting on this key, and so ahead of a newcomer. */
  waitingOn(key: string): boolean {
    return this.waiters.some((waiter) => waiter.blocked.keys.includes(key));
  }

  /** Gives every waiter, oldest first, another chance, until none of them can go. */
  wake(): void {
    if (this.waking) {
      return; // whoever's already looping will see the change
    }
    this.waking = true;
    try {
      let progress = true;
      while (progress) {
        progress = false;
        for (const waiter of this.waiters) {
          let reply: Buffer | null;
          try {
            reply = waiter.blocked.attempt();
          } catch (error) {
            reply = this.onError(error);
          }
          if (reply !== null) {
            this.remove(waiter);
            waiter.done(reply);
            progress = true;
            break; // that may have changed things for the others, so start over
          }
        }
      }
    } finally {
      this.waking = false;
    }
  }

  cancel(client: Client): void {
    for (const waiter of this.waiters.filter((w) => w.client === client)) {
      this.remove(waiter);
    }
  }

  private remove(waiter: Waiter): boolean {
    const index = this.waiters.indexOf(waiter);
    if (index < 0) {
      return false;
    }
    this.waiters.splice(index, 1);
    if (waiter.timer !== undefined) {
      clearTimeout(waiter.timer);
    }
    return true;
  }
}
