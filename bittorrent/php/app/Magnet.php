<?php

declare(strict_types=1);

/** A magnet link: magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url> */
final class Magnet
{
    private const HASH_PREFIX = 'urn:btih:';

    public function __construct(
        public readonly string $infoHash,
        public readonly ?string $name,
        public readonly ?string $trackerUrl,
    ) {
    }

    public static function parse(string $link): self
    {
        if (!str_starts_with($link, 'magnet:?')) {
            throw new InvalidArgumentException("not a magnet link: $link");
        }
        $infoHash = null;
        $name = null;
        $tracker = null;
        foreach (explode('&', substr($link, strlen('magnet:?'))) as $parameter) {
            $equals = strpos($parameter, '=');
            if ($equals === false) {
                continue;
            }
            $key = substr($parameter, 0, $equals);
            $value = urldecode(substr($parameter, $equals + 1));
            switch ($key) {
                case 'xt':
                    if (str_starts_with($value, self::HASH_PREFIX)) {
                        $hex = substr($value, strlen(self::HASH_PREFIX));
                        if (preg_match('/^(?:[0-9a-fA-F]{2})*$/', $hex) !== 1) {
                            throw new InvalidArgumentException("info hash isn't hex: $hex");
                        }
                        $infoHash = hex2bin($hex);
                    }
                    break;
                case 'dn':
                    $name = $value;
                    break;
                case 'tr':
                    $tracker ??= $value; // we only use the first tracker
                    break;
            }
        }
        if ($infoHash === null) {
            throw new InvalidArgumentException('magnet link has no xt=urn:btih: info hash');
        }
        return new self($infoHash, $name, $tracker);
    }

    /** Trackers are the only way we find peers, so a link without one is no use past magnet_parse. */
    public function requireTracker(): string
    {
        if ($this->trackerUrl === null) {
            throw new InvalidArgumentException('magnet link has no tr= tracker URL');
        }
        return $this->trackerUrl;
    }
}
