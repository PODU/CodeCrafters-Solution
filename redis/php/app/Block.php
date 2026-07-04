<?php
// What a blocking command (BLPOP, XREAD BLOCK, WAIT) hands back when it can't
// answer yet. The client stops processing input until the block ends, while
// everyone else carries on. After every change Commands asks each waiting
// block, oldest first, whether it can answer now.

final class Block
{
    public bool $active = true;
    public ?Client $client = null;
    private bool $cleanedUp = false;

    /**
     * @param Closure $retry     fn(): ?string, the reply, or null while it still has to wait
     * @param Closure $onTimeout fn(): string, the reply once the deadline passes
     * @param int|null $deadline epoch milliseconds, or null to wait forever
     * @param Closure|null $cleanup called exactly once, however the block ends
     */
    public function __construct(
        private Closure $retry,
        private Closure $onTimeout,
        public ?int $deadline,
        private ?Closure $cleanup = null,
    ) {
    }

    /** retry(), with errors (like WRONGTYPE once a key changes type) turned into replies. */
    public function attempt(): ?string
    {
        try {
            return ($this->retry)();
        } catch (CommandError $e) {
            return Resp::error($e->getMessage());
        }
    }

    public function timeoutReply(): string
    {
        return ($this->onTimeout)();
    }

    public function cleanup(): void
    {
        if ($this->cleanedUp) {
            return;
        }
        $this->cleanedUp = true;
        if ($this->cleanup !== null) {
            ($this->cleanup)();
        }
    }
}
