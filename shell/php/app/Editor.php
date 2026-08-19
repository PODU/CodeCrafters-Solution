<?php

declare(strict_types=1);

/**
 * Raw mode through stty, which works on whatever its stdin is. Only used when stdin
 * is a terminal; the editor itself runs either way.
 */
final class Terminal
{
    private ?string $original = null;

    public function __construct()
    {
        if (stream_isatty(STDIN)) {
            $this->original = $this->stty(['-g']);
        }
    }

    public function enterRawMode(): void
    {
        // -isig hands us Ctrl-C as a plain byte, so it can clear the line while editing.
        if ($this->original !== null) {
            $this->stty(['-icanon', '-echo', '-isig', 'min', '1', 'time', '0']);
        }
    }

    public function leaveRawMode(): void
    {
        if ($this->original !== null) {
            $this->stty([$this->original]);
        }
    }

    /** @param list<string> $args */
    private function stty(array $args): ?string
    {
        $spec = [0 => STDIN, 1 => ['pipe', 'w'], 2 => ['file', '/dev/null', 'w']];
        $process = @proc_open(['stty', ...$args], $spec, $pipes);
        if ($process === false) {
            return null;
        }
        $output = trim((string) stream_get_contents($pipes[1]));
        fclose($pipes[1]);
        return proc_close($process) === 0 ? $output : null;
    }
}

/**
 * A small stand-in for readline: typing, cursor keys, history and TAB completion.
 * The line is kept as UTF-8 bytes; the cursor moves by whole characters.
 */
final class LineEditor
{
    private const BELL = "\x07";
    private const CLEAR_LINE = "\r\e[K";

    private const CTRL_A = 1;
    private const CTRL_C = 3;
    private const CTRL_D = 4;
    private const CTRL_E = 5;
    private const BACKSPACE = 8;
    private const TAB = 9;
    private const NEWLINE = 10;
    private const RETURN = 13;
    private const CTRL_U = 21;
    private const ESCAPE = 27;
    private const DELETE = 127;

    private Terminal $terminal;
    private string $prompt = '';
    /** @var list<string> one UTF-8 character per element */
    private array $line = [];
    private int $cursor = 0;

    public function __construct(private readonly History $history, private readonly Completer $completer)
    {
        $this->terminal = new Terminal();
        stream_set_read_buffer(STDIN, 0);
    }

    /** The next line, or null at end of input. */
    public function readLine(string $prompt): ?string
    {
        // Go raw before showing the prompt, so nothing typed straight away gets echoed
        // by the terminal behind our back.
        $this->terminal->enterRawMode();
        try {
            self::write($prompt);
            return $this->edit($prompt);
        } finally {
            $this->terminal->leaveRawMode();
        }
    }

    private static function write(string $text): void
    {
        fwrite(STDOUT, $text);
        fflush(STDOUT);
    }

    private static function moveLeft(int $columns): string
    {
        return $columns === 0 ? '' : "\e[{$columns}D";
    }

    /** One byte, or -1 at end of input. A signal can interrupt a read without ending it. */
    private static function readByte(): int
    {
        while (true) {
            $byte = fread(STDIN, 1);
            if ($byte !== false && $byte !== '') {
                return ord($byte);
            }
            if (feof(STDIN) || $byte === false) {
                return -1;
            }
        }
    }

    private function text(): string
    {
        return implode('', $this->line);
    }

    private function rest(): string
    {
        return implode('', array_slice($this->line, $this->cursor));
    }

    private function edit(string $prompt): ?string
    {
        $this->prompt = $prompt;
        $this->line = [];
        $this->cursor = 0;
        $position = count($this->history->entries);
        $unfinished = '';
        $previousWasTab = false;

        while (true) {
            $key = self::readByte();
            switch (true) {
                case $key === -1:
                    return $this->line === [] ? null : $this->text();
                case $key === self::NEWLINE || $key === self::RETURN:
                    self::write("\n");
                    return $this->text();
                case $key === self::TAB:
                    $this->complete($previousWasTab);
                    break;
                case $key === self::BACKSPACE || $key === self::DELETE:
                    $this->deleteBeforeCursor();
                    break;
                case $key === self::ESCAPE:
                    if (self::readByte() !== ord('[')) {
                        break;
                    }
                    $entries = $this->history->entries;
                    switch (self::readByte()) {
                        case ord('A'):
                            if ($position > 0) {
                                if ($position === count($entries)) {
                                    $unfinished = $this->text();
                                }
                                $position--;
                                $this->replaceLine($entries[$position]);
                            }
                            break;
                        case ord('B'):
                            if ($position < count($entries)) {
                                $position++;
                                $this->replaceLine($position === count($entries) ? $unfinished : $entries[$position]);
                            }
                            break;
                        case ord('C'):
                            $this->moveCursor(min($this->cursor + 1, count($this->line)));
                            break;
                        case ord('D'):
                            $this->moveCursor(max($this->cursor - 1, 0));
                            break;
                        case ord('H'):
                            $this->moveCursor(0);
                            break;
                        case ord('F'):
                            $this->moveCursor(count($this->line));
                            break;
                        case ord('3'):
                            self::readByte(); // the ~ that ends the Delete key's sequence
                            $this->deleteAtCursor();
                            break;
                    }
                    break;
                case $key === self::CTRL_A:
                    $this->moveCursor(0);
                    break;
                case $key === self::CTRL_E:
                    $this->moveCursor(count($this->line));
                    break;
                case $key === self::CTRL_U:
                    $this->line = array_slice($this->line, $this->cursor);
                    $this->cursor = 0;
                    $this->redraw();
                    break;
                case $key === self::CTRL_C:
                    self::write("^C\n{$prompt}");
                    $this->line = [];
                    $this->cursor = 0;
                    $position = count($this->history->entries);
                    $unfinished = '';
                    break;
                case $key === self::CTRL_D:
                    if ($this->line === []) {
                        self::write("\n");
                        return null;
                    }
                    $this->deleteAtCursor();
                    break;
                case $key >= 0x20:
                    $this->insert(self::readCharacter($key));
                    break;
            }
            $previousWasTab = $key === self::TAB;
        }
    }

    /** Non-ASCII characters arrive as several bytes, and the first says how many follow. */
    private static function readCharacter(int $first): string
    {
        $extra = $first >= 0xF0 ? 3 : ($first >= 0xE0 ? 2 : ($first >= 0xC0 ? 1 : 0));
        $bytes = chr($first);
        for ($i = 0; $i < $extra; $i++) {
            $byte = self::readByte();
            if ($byte >= 0) {
                $bytes .= chr($byte);
            }
        }
        return $bytes;
    }

    /** @return list<string> */
    private static function characters(string $text): array
    {
        $characters = preg_split('//u', $text, -1, PREG_SPLIT_NO_EMPTY);
        return $characters === false ? str_split($text) : $characters;
    }

    private function complete(bool $secondTabInARow): void
    {
        // The completer works in bytes, the editor in characters.
        $before = implode('', array_slice($this->line, 0, $this->cursor));
        $completion = $this->completer->complete($this->text(), strlen($before));
        if ($completion->replacement !== null) {
            $head = self::characters(substr($before, 0, $completion->wordStart));
            $inserted = self::characters($completion->replacement);
            $this->line = [...$head, ...$inserted, ...array_slice($this->line, $this->cursor)];
            $this->cursor = count($head) + count($inserted);
            $this->redraw();
        } elseif ($secondTabInARow && $completion->choices !== []) {
            self::write("\n" . implode('  ', $completion->choices) . "\n");
            $this->redraw();
        } else {
            self::write(self::BELL);
        }
    }

    private function insert(string $character): void
    {
        array_splice($this->line, $this->cursor, 0, [$character]);
        $this->cursor++;
        $rest = array_slice($this->line, $this->cursor);
        self::write($character . implode('', $rest) . self::moveLeft(count($rest)));
    }

    private function deleteBeforeCursor(): void
    {
        if ($this->cursor === 0) {
            return;
        }
        array_splice($this->line, $this->cursor - 1, 1);
        $this->cursor--;
        $rest = array_slice($this->line, $this->cursor);
        self::write("\x08" . implode('', $rest) . ' ' . self::moveLeft(count($rest) + 1));
    }

    private function deleteAtCursor(): void
    {
        if ($this->cursor === count($this->line)) {
            return;
        }
        array_splice($this->line, $this->cursor, 1);
        $rest = array_slice($this->line, $this->cursor);
        self::write(implode('', $rest) . ' ' . self::moveLeft(count($rest) + 1));
    }

    private function moveCursor(int $position): void
    {
        if ($position < $this->cursor) {
            self::write(self::moveLeft($this->cursor - $position));
        } elseif ($position > $this->cursor) {
            self::write("\e[" . ($position - $this->cursor) . 'C');
        }
        $this->cursor = $position;
    }

    private function replaceLine(string $text): void
    {
        $this->line = self::characters($text);
        $this->cursor = count($this->line);
        $this->redraw();
    }

    private function redraw(): void
    {
        $after = count($this->line) - $this->cursor;
        self::write(self::CLEAR_LINE . $this->prompt . $this->text() . self::moveLeft($after));
    }
}
