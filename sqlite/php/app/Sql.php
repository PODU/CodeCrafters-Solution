<?php

declare(strict_types=1);

interface Expr
{
}

/** offset is where the name starts in the SQL, for pointing at it in an error. */
final class ColumnExpr implements Expr
{
    public function __construct(public readonly string $name, public readonly ?int $offset = null)
    {
    }
}

/** A call to an ordinary function, like length(name). The name is kept lowercase. */
final class FunctionExpr implements Expr
{
    /** @param list<Expr> $arguments */
    public function __construct(
        public readonly string $name,
        public readonly array $arguments,
        public readonly int $offset,
    ) {
    }
}

final class LiteralExpr implements Expr
{
    public function __construct(public readonly int|float|string|null $value)
    {
    }
}

final class BinaryExpr implements Expr
{
    public function __construct(
        public readonly string $operator,
        public readonly Expr $left,
        public readonly Expr $right,
    ) {
    }
}

final class CountStarExpr implements Expr
{
}

final class StarExpr implements Expr
{
}

/** aliases has the AS name of each column, or null where there isn't one. */
final class Select
{
    /**
     * @param list<Expr> $columns
     * @param list<?string> $aliases
     */
    public function __construct(
        public readonly array $columns,
        public readonly string $table,
        public readonly ?Expr $where,
        public readonly ?int $limit,
        public readonly array $aliases = [],
    ) {
    }
}

/** A column's type affinity, which decides how values are converted when compared. */
enum Affinity
{
    case Integer;
    case Text;
    case Blob;
    case Real;
    case Numeric;
    /** What a literal has: it takes on the other side's affinity, if any. */
    case None;

    public function isNumeric(): bool
    {
        return $this === self::Integer || $this === self::Real || $this === self::Numeric;
    }
}

/**
 * The columns of a table, in the order they're stored, with their declared
 * types ("" if none). rowidAlias is the INTEGER PRIMARY KEY column, or -1.
 * That column is stored as NULL, because its real value is the rowid.
 *
 * A WITHOUT ROWID table is stored as an index b-tree instead. Each entry holds
 * the primary key columns first, in primaryKey order, then the other columns
 * in table order.
 */
final class CreateTable
{
    /**
     * @param list<string> $columns
     * @param list<string> $types
     * @param list<int> $primaryKey
     */
    public function __construct(
        public readonly string $name,
        public readonly array $columns,
        public readonly array $types,
        public readonly int $rowidAlias,
        public readonly array $primaryKey = [],
        public readonly bool $withoutRowid = false,
    ) {
    }

    /** https://www.sqlite.org/datatype3.html#determination_of_column_affinity */
    public function affinity(int $column): Affinity
    {
        $type = strtoupper($this->types[$column]);
        return match (true) {
            str_contains($type, 'INT') => Affinity::Integer,
            str_contains($type, 'CHAR'), str_contains($type, 'CLOB'), str_contains($type, 'TEXT') => Affinity::Text,
            $type === '' || str_contains($type, 'BLOB') => Affinity::Blob,
            str_contains($type, 'REAL'), str_contains($type, 'FLOA'), str_contains($type, 'DOUB') => Affinity::Real,
            default => Affinity::Numeric,
        };
    }

    /**
     * SQLite stores a whole-number REAL as an integer to save space, and
     * turns it back into a REAL when reading.
     */
    public function isReal(int $column): bool
    {
        return $this->affinity($column) === Affinity::Real;
    }
}

/**
 * partial means the index has a WHERE clause of its own, so it only covers some rows.
 * searchable is false when the first column is DESC or uses another collation,
 * like NOCASE, so its entries aren't in the order a plain comparison expects.
 */
final class CreateIndex
{
    /** @param list<string> $columns */
    public function __construct(
        public readonly string $name,
        public readonly string $table,
        public readonly array $columns,
        public readonly bool $partial,
        public readonly bool $searchable = true,
    ) {
    }
}

/** CREATE VIEW name AS select. Only views without a column list of their own. */
final class CreateView
{
    public function __construct(public readonly string $name, public readonly Select $select)
    {
    }
}

enum Kind
{
    case Word;
    case Quoted;
    case String;
    case Number;
    case Symbol;
    case End;
}

/** Word is a keyword or a bare name, Quoted a name in "", `` or [] quotes. */
final class Token
{
    /** offset is where the token starts in the SQL. */
    public function __construct(public readonly Kind $kind, public readonly string $text, public readonly int $offset = 0)
    {
    }

    public function is(string $keyword): bool
    {
        return ($this->kind === Kind::Word || $this->kind === Kind::Symbol) && strcasecmp($this->text, $keyword) === 0;
    }

    public function isName(): bool
    {
        return $this->kind === Kind::Word || $this->kind === Kind::Quoted;
    }
}

/**
 * A small hand-written SQL parser. It knows SELECT ... FROM ... WHERE ... LIMIT,
 * plus enough of CREATE TABLE and CREATE INDEX to read the schema.
 *
 * It works on bytes. Any byte from 0x80 up counts as a letter, so names
 * written in UTF-8 still come through whole.
 */
final class Sql
{
    private const COLUMN_CONSTRAINTS = [
        'CONSTRAINT', 'PRIMARY', 'NOT', 'NULL', 'UNIQUE', 'CHECK', 'DEFAULT',
        'COLLATE', 'REFERENCES', 'GENERATED', 'AS',
    ];

    /** @var list<Token> */
    private readonly array $tokens;
    private int $position = 0;

    private function __construct(string $sql)
    {
        $this->tokens = self::tokenize($sql);
    }

    public static function parseSelect(string $sql): Select
    {
        $parser = new self($sql);
        $select = $parser->select();
        $parser->finish();
        return $select;
    }

    public static function parseCreateTable(string $sql): CreateTable
    {
        return (new self($sql))->createTable();
    }

    public static function parseCreateIndex(string $sql): CreateIndex
    {
        return (new self($sql))->createIndex();
    }

    public static function parseCreateView(string $sql): CreateView
    {
        $parser = new self($sql);
        $view = $parser->createView();
        $parser->finish();
        return $view;
    }

    /** @return list<Token> */
    private static function tokenize(string $sql): array
    {
        $tokens = [];
        $length = strlen($sql);
        $i = 0;
        while ($i < $length) {
            $c = $sql[$i];
            if (self::isWhitespace($c)) {
                $i++;
            } elseif (substr_compare($sql, '--', $i, 2) === 0) {
                $end = strpos($sql, "\n", $i);
                $i = $end === false ? $length : $end;
            } elseif ($c === '\'' || $c === '"' || $c === '`' || $c === '[') {
                $start = $i;
                $close = $c === '[' ? ']' : $c;
                $text = '';
                $i++;
                while (true) {
                    if ($i >= $length) {
                        throw new InvalidArgumentException("unterminated $c in: $sql");
                    }
                    $d = $sql[$i++];
                    if ($d === $close) {
                        // A doubled quote stands for one quote character.
                        if ($close !== ']' && $i < $length && $sql[$i] === $close) {
                            $text .= $close;
                            $i++;
                            continue;
                        }
                        break;
                    }
                    $text .= $d;
                }
                $tokens[] = new Token($c === '\'' ? Kind::String : Kind::Quoted, $text, $start);
            } elseif (self::isDigit($c) || ($c === '.' && $i + 1 < $length && self::isDigit($sql[$i + 1]))) {
                $start = $i;
                while ($i < $length && (self::isLetterOrDigit($sql[$i]) || $sql[$i] === '.')) {
                    $i++;
                }
                $tokens[] = new Token(Kind::Number, substr($sql, $start, $i - $start), $start);
            } elseif (self::isLetter($c) || $c === '_') {
                $start = $i;
                while ($i < $length && (self::isLetterOrDigit($sql[$i]) || $sql[$i] === '_' || $sql[$i] === '$')) {
                    $i++;
                }
                $tokens[] = new Token(Kind::Word, substr($sql, $start, $i - $start), $start);
            } else {
                $two = substr($sql, $i, 2);
                if (in_array($two, ['<=', '>=', '<>', '!=', '=='], true)) {
                    $tokens[] = new Token(Kind::Symbol, $two, $i);
                    $i += 2;
                } else {
                    $tokens[] = new Token(Kind::Symbol, $c, $i);
                    $i++;
                }
            }
        }
        $tokens[] = new Token(Kind::End, '', $length);
        return $tokens;
    }

    /** The same characters as Java's Character.isWhitespace, in ASCII. */
    private static function isWhitespace(string $c): bool
    {
        return strpos(" \t\n\x0B\f\r\x1C\x1D\x1E\x1F", $c) !== false;
    }

    private static function isDigit(string $c): bool
    {
        return $c >= '0' && $c <= '9';
    }

    private static function isLetter(string $c): bool
    {
        return ($c >= 'a' && $c <= 'z') || ($c >= 'A' && $c <= 'Z') || ord($c) >= 0x80;
    }

    private static function isLetterOrDigit(string $c): bool
    {
        return self::isLetter($c) || self::isDigit($c);
    }

    private function select(): Select
    {
        $this->expect('SELECT');
        $columns = [];
        $aliases = [];
        do {
            $columns[] = $this->resultColumn();
            $aliases[] = $this->accept('AS') ? $this->name() : null;
        } while ($this->accept(','));
        $this->expect('FROM');
        $table = $this->name();

        $where = null;
        if ($this->accept('WHERE')) {
            $where = $this->expression();
        }
        $limit = null;
        if ($this->accept('LIMIT')) {
            $text = ($this->accept('-') ? '-' : '') . $this->expectKind(Kind::Number)->text;
            $limit = Values::parseInt($text) ?? throw new InvalidArgumentException("For input string: \"$text\"");
        }
        return new Select($columns, $table, $where, $limit, $aliases);
    }

    private function resultColumn(): Expr
    {
        if ($this->accept('*')) {
            return new StarExpr();
        }
        if ($this->peek()->is('COUNT') && $this->tokens[$this->position + 1]->is('(')) {
            $this->position += 2;
            $this->expect('*');
            $this->expect(')');
            return new CountStarExpr();
        }
        return $this->expression();
    }

    // Precedence, loosest first: OR, AND, comparisons.

    private function expression(): Expr
    {
        $left = $this->and();
        while ($this->accept('OR')) {
            $left = new BinaryExpr('OR', $left, $this->and());
        }
        return $left;
    }

    private function and(): Expr
    {
        $left = $this->comparison();
        while ($this->accept('AND')) {
            $left = new BinaryExpr('AND', $left, $this->comparison());
        }
        return $left;
    }

    private function comparison(): Expr
    {
        $left = $this->primary();
        foreach (['=', '==', '!=', '<>', '<=', '>=', '<', '>'] as $operator) {
            if ($this->accept($operator)) {
                $normalized = match ($operator) {
                    '==' => '=',
                    '<>' => '!=',
                    default => $operator,
                };
                return new BinaryExpr($normalized, $left, $this->primary());
            }
        }
        // x IS [NOT] y, and the shorthands x ISNULL, x NOTNULL and x NOT NULL.
        if ($this->accept('IS')) {
            $operator = $this->accept('NOT') ? 'IS NOT' : 'IS';
            return new BinaryExpr($operator, $left, $this->primary());
        }
        if ($this->accept('ISNULL')) {
            return new BinaryExpr('IS', $left, new LiteralExpr(null));
        }
        if ($this->accept('NOTNULL')) {
            return new BinaryExpr('IS NOT', $left, new LiteralExpr(null));
        }
        if ($this->peek()->is('NOT') && $this->tokens[$this->position + 1]->is('NULL')) {
            $this->position += 2;
            return new BinaryExpr('IS NOT', $left, new LiteralExpr(null));
        }
        return $left;
    }

    private function primary(): Expr
    {
        $token = $this->peek();
        if ($this->accept('(')) {
            $inner = $this->expression();
            $this->expect(')');
            return $inner;
        }
        if ($this->accept('-')) {
            return new LiteralExpr(-self::number($this->expectKind(Kind::Number)->text));
        }
        if ($token->kind === Kind::String) {
            $this->position++;
            return new LiteralExpr($token->text);
        }
        if ($token->kind === Kind::Number) {
            $this->position++;
            return new LiteralExpr(self::number($token->text));
        }
        if ($this->accept('NULL')) {
            return new LiteralExpr(null);
        }
        if ($token->kind === Kind::Word && $this->tokens[$this->position + 1]->is('(')) {
            $this->position += 2;
            $arguments = [];
            if (!$this->accept(')')) {
                do {
                    $arguments[] = $this->expression();
                } while ($this->accept(','));
                $this->expect(')');
            }
            return new FunctionExpr(strtolower($token->text), $arguments, $token->offset);
        }
        $column = $this->peek();
        $this->name();
        if ($this->accept('.')) {
            $column = $this->peek(); // table.column: there's only ever one table, so drop its name
            $this->name();
        }
        return new ColumnExpr($column->text, $column->offset);
    }

    private static function number(string $text): int|float
    {
        return Values::parseInt($text)
            ?? Values::parseFloat($text)
            ?? throw new InvalidArgumentException("For input string: \"$text\"");
    }

    /**
     * CREATE TABLE name (column type constraints..., table constraints...)
     * Constraints are skipped, except to spot the INTEGER PRIMARY KEY.
     */
    private function createTable(): CreateTable
    {
        $this->expect('CREATE');
        if (!$this->accept('TEMP')) {
            $this->accept('TEMPORARY');
        }
        $this->expect('TABLE');
        $this->skipIfNotExists();
        $name = $this->qualifiedName();
        $this->expect('(');

        $columns = [];
        $types = [];
        $rowidAlias = -1;
        $integerColumns = [];
        $primaryKeyNames = [];
        do {
            $definition = $this->definitionTokens();
            $first = $definition[0];
            if ($first->is('CONSTRAINT') || $first->is('PRIMARY') || $first->is('UNIQUE')
                    || $first->is('CHECK') || $first->is('FOREIGN')) {
                // A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
                if ($first->is('PRIMARY') && count($definition) === 5
                        && in_array($definition[3]->text, $integerColumns, true)) {
                    $rowidAlias = array_search($definition[3]->text, $columns, true);
                }
                $primaryKeyNames = self::primaryKeyNames($definition) ?? $primaryKeyNames;
                continue;
            }
            $columns[] = $first->text;
            $types[] = self::declaredType($definition);
            $integerType = count($definition) > 1 && $definition[1]->is('INTEGER');
            if ($integerType) {
                $integerColumns[] = $first->text;
            }
            for ($i = 1; $i + 1 < count($definition); $i++) {
                if ($definition[$i]->is('PRIMARY') && $definition[$i + 1]->is('KEY')) {
                    $primaryKeyNames = [$first->text];
                    if ($integerType && !($i + 2 < count($definition) && $definition[$i + 2]->is('DESC'))) {
                        $rowidAlias = count($columns) - 1;
                    }
                }
            }
        } while ($this->accept(','));
        $this->expect(')');

        // Table options, like WITHOUT ROWID or STRICT, separated by commas.
        $withoutRowid = false;
        do {
            if ($this->accept('WITHOUT')) {
                $this->expect('ROWID');
                $withoutRowid = true;
            } else {
                $this->accept('STRICT');
            }
        } while ($this->accept(','));

        $primaryKey = [];
        foreach ($primaryKeyNames as $keyName) {
            foreach ($columns as $i => $column) {
                if (strcasecmp($column, $keyName) === 0 && !in_array($i, $primaryKey, true)) {
                    $primaryKey[] = $i;
                }
            }
        }
        // A WITHOUT ROWID table has no rowid, so nothing can stand in for it.
        return new CreateTable($name, $columns, $types, $withoutRowid ? -1 : $rowidAlias, $primaryKey, $withoutRowid);
    }

    /**
     * The column names in a PRIMARY KEY (a, b COLLATE x DESC, ...) table
     * constraint, which may have CONSTRAINT name in front. Null for any other constraint.
     *
     * @param list<Token> $definition
     * @return list<string>|null
     */
    private static function primaryKeyNames(array $definition): ?array
    {
        $start = $definition[0]->is('CONSTRAINT') ? 2 : 0;
        if (!isset($definition[$start + 2]) || !$definition[$start]->is('PRIMARY')
                || !$definition[$start + 2]->is('(')) {
            return null;
        }
        $names = [];
        $depth = 0;
        for ($i = $start + 2; $i < count($definition); $i++) {
            $token = $definition[$i];
            if ($token->is('(')) {
                $depth++;
            } elseif ($token->is(')')) {
                $depth--;
            } elseif ($depth === 1 && $token->isName() && ($definition[$i - 1]->is('(') || $definition[$i - 1]->is(','))) {
                $names[] = $token->text;
            }
        }
        return $names;
    }

    /**
     * The words after a column's name and before its first constraint, like "VARCHAR ( 20 )".
     *
     * @param list<Token> $definition
     */
    private static function declaredType(array $definition): string
    {
        $words = [];
        foreach (array_slice($definition, 1) as $token) {
            foreach (self::COLUMN_CONSTRAINTS as $constraint) {
                if ($token->is($constraint)) {
                    break 2;
                }
            }
            $words[] = $token->text;
        }
        return implode(' ', $words);
    }

    /**
     * The tokens of one column or constraint definition, up to the comma or bracket that ends it.
     *
     * @return list<Token>
     */
    private function definitionTokens(): array
    {
        $definition = [];
        $depth = 0;
        while (true) {
            $token = $this->peek();
            if ($token->kind === Kind::End) {
                throw new InvalidArgumentException('CREATE TABLE ended early');
            }
            if ($depth === 0 && ($token->is(',') || $token->is(')'))) {
                if ($definition === []) {
                    throw new InvalidArgumentException('empty column definition');
                }
                return $definition;
            }
            if ($token->is('(')) {
                $depth++;
            } elseif ($token->is(')')) {
                $depth--;
            }
            $definition[] = $token;
            $this->position++;
        }
    }

    /** CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...) */
    private function createIndex(): CreateIndex
    {
        $this->expect('CREATE');
        $this->accept('UNIQUE');
        $this->expect('INDEX');
        $this->skipIfNotExists();
        $name = $this->qualifiedName();
        $this->expect('ON');
        $table = $this->name();
        $this->expect('(');
        $columns = [];
        $searchable = true;
        do {
            $columns[] = $this->name();
            $first = count($columns) === 1;
            if ($this->accept('COLLATE') && strcasecmp($this->name(), 'BINARY') !== 0 && $first) {
                $searchable = false;
            }
            if (!$this->accept('ASC') && $this->accept('DESC') && $first) {
                $searchable = false;
            }
        } while ($this->accept(','));
        $this->expect(')');
        return new CreateIndex($name, $table, $columns, $this->accept('WHERE'), $searchable);
    }

    /** CREATE [TEMP] VIEW [IF NOT EXISTS] name AS select */
    private function createView(): CreateView
    {
        $this->expect('CREATE');
        if (!$this->accept('TEMP')) {
            $this->accept('TEMPORARY');
        }
        $this->expect('VIEW');
        $this->skipIfNotExists();
        $name = $this->qualifiedName();
        $this->expect('AS');
        return new CreateView($name, $this->select());
    }

    private function skipIfNotExists(): void
    {
        if ($this->accept('IF')) {
            $this->expect('NOT');
            $this->expect('EXISTS');
        }
    }

    /** A name, possibly with a schema in front of it, as in main.apples. */
    private function qualifiedName(): string
    {
        $name = $this->name();
        if ($this->accept('.')) {
            $name = $this->name();
        }
        return $name;
    }

    private function peek(): Token
    {
        return $this->tokens[$this->position];
    }

    private function accept(string $text): bool
    {
        if ($this->peek()->is($text)) {
            $this->position++;
            return true;
        }
        return false;
    }

    private function expect(string $text): void
    {
        if (!$this->accept($text)) {
            throw $this->error('expected ' . strtoupper($text));
        }
    }

    private function expectKind(Kind $kind): Token
    {
        $token = $this->peek();
        if ($token->kind !== $kind) {
            throw $this->error('expected a ' . strtolower($kind->name));
        }
        $this->position++;
        return $token;
    }

    private function name(): string
    {
        $token = $this->peek();
        if (!$token->isName() && $token->kind !== Kind::String) {
            throw $this->error('expected a name');
        }
        $this->position++;
        return $token->text;
    }

    private function finish(): void
    {
        $this->accept(';');
        if ($this->peek()->kind !== Kind::End) {
            throw $this->error('unexpected text');
        }
    }

    private function error(string $message): InvalidArgumentException
    {
        $token = $this->peek();
        $near = $token->kind === Kind::End ? 'the end' : "\"$token->text\"";
        return new InvalidArgumentException("$message near $near");
    }
}
