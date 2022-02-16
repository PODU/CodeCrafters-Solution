<?php

declare(strict_types=1);

/**
 * Thrown for mistakes in the query itself, like a table that doesn't exist.
 * offset is where in the SQL the mistake is, when that's known.
 */
final class QueryException extends Exception
{
    public function __construct(string $message, public readonly ?int $offset = null)
    {
        parent::__construct($message);
    }
}

/**
 * One decoded row, with the INTEGER PRIMARY KEY column filled in from the rowid.
 * Values are in table order. A WITHOUT ROWID table's rows have no rowid, so it's 0.
 */
final class Row
{
    /** @param list<int|float|string|Blob|null> $values */
    public function __construct(
        public readonly int $rowid,
        public readonly array $values,
        public readonly CreateTable $definition,
    ) {
    }

    public static function indexOf(CreateTable $definition, string $name): int
    {
        foreach ($definition->columns as $i => $column) {
            if (strcasecmp($column, $name) === 0) {
                return $i;
            }
        }
        return -1;
    }

    public function get(string $name): int|float|string|Blob|null
    {
        $index = self::indexOf($this->definition, $name);
        if ($index < 0) {
            return $this->rowid; // checkColumns already made sure this is rowid, oid or _rowid_
        }
        if ($index === $this->definition->rowidAlias) {
            return $this->rowid;
        }
        // Rows written before an ALTER TABLE ADD COLUMN are short the new columns.
        $value = $this->values[$index] ?? null;
        if (is_int($value) && $this->definition->isReal($index)) {
            return (float) $value;
        }
        return $value;
    }
}

/** Runs a SELECT against one table, using an index when the WHERE clause allows it. */
final class Query
{
    /** The functions there are besides COUNT(*), and how many arguments each takes. */
    private const FUNCTIONS = ['length' => 1, 'lower' => 1, 'upper' => 1, 'typeof' => 1];

    private readonly BTree $btree;

    public function __construct(private readonly Database $database)
    {
        $this->btree = new BTree($database);
    }

    /** Returns the output, so nothing is printed if the query fails halfway. */
    public function run(Select $select): string
    {
        $schema = $this->database->schema();
        $table = null;
        foreach ($schema as $entry) {
            if (($entry->type === 'table' || $entry->type === 'view')
                    && strcasecmp($entry->name, $select->table) === 0) {
                $table = $entry;
                break;
            }
        }
        if ($table === null) {
            throw new QueryException("no such table: $select->table");
        }
        if ($table->type === 'view') {
            return $this->run(self::throughView(Sql::parseCreateView($table->sql), $select));
        }
        $definition = Sql::parseCreateTable($table->sql);

        $columns = self::expandStar($select->columns, $definition);
        foreach ($columns as $column) {
            self::checkColumns($column, $definition);
        }
        if ($select->where !== null) {
            self::checkColumns($select->where, $definition);
        }

        $counting = false;
        foreach ($columns as $column) {
            $counting = $counting || $column instanceof CountStarExpr;
        }
        if ($counting && count($columns) > 1) {
            throw new QueryException('COUNT(*) can\'t be mixed with other columns here');
        }
        // LIMIT counts output rows, and a negative LIMIT means no limit at all.
        $limit = $select->limit === null || $select->limit < 0 ? PHP_INT_MAX : $select->limit;
        if ($limit === 0) {
            return '';
        }
        // COUNT(*) on its own: no need to look at the rows themselves.
        if ($counting && $select->where === null) {
            return $this->btree->countRows($table->rootPage) . "\n";
        }

        $count = 0;
        $output = '';
        $this->forEachRow($schema, $table, $definition, $select->where,
            function (int $rowid, array $values) use ($select, $definition, $columns, $counting, $limit, &$count, &$output): bool {
                $row = new Row($rowid, $values, $definition);
                if ($select->where !== null && !self::isTrue(self::evaluate($select->where, $row))) {
                    return true;
                }
                $count++;
                if ($counting) {
                    return true; // COUNT(*) is one output row however many it counts, so LIMIT can't stop it
                }
                $output .= implode('|', array_map(
                    static fn (Expr $column): string => Values::format(self::evaluate($column, $row)),
                    $columns,
                )) . "\n";
                return $count < $limit;
            });
        return $counting ? "$count\n" : $output;
    }

    /**
     * Rewrites a query on a view as one on the table under it: the view's
     * WHERE clause is ANDed with the query's, and the query's columns are
     * replaced by what they stand for in the view.
     */
    private static function throughView(CreateView $view, Select $select): Select
    {
        $inner = $view->select;
        if ($inner->limit !== null) {
            throw new QueryException('views with LIMIT aren\'t supported');
        }
        $columns = $select->columns;
        $where = $select->where;
        if (!(count($inner->columns) === 1 && $inner->columns[0] instanceof StarExpr)) {
            $byName = [];
            foreach ($inner->columns as $i => $column) {
                $name = $inner->aliases[$i] ?? ($column instanceof ColumnExpr ? $column->name : null);
                if ($name === null || $column instanceof StarExpr || $column instanceof CountStarExpr) {
                    throw new QueryException('views of anything but named columns aren\'t supported');
                }
                $byName[strtolower($name)] ??= $column;
            }
            $columns = [];
            foreach ($select->columns as $column) {
                if ($column instanceof StarExpr) {
                    array_push($columns, ...$inner->columns);
                } else {
                    $columns[] = self::substitute($column, $byName);
                }
            }
            $where = $where === null ? null : self::substitute($where, $byName);
        }
        if ($inner->where !== null) {
            $where = $where === null ? $inner->where : new BinaryExpr('AND', $inner->where, $where);
        }
        return new Select($columns, $inner->table, $where, $select->limit);
    }

    /** @param array<string, Expr> $byName */
    private static function substitute(Expr $expr, array $byName): Expr
    {
        return match (true) {
            $expr instanceof ColumnExpr => $byName[strtolower($expr->name)]
                ?? throw new QueryException("no such column: $expr->name", $expr->offset),
            $expr instanceof BinaryExpr => new BinaryExpr(
                $expr->operator,
                self::substitute($expr->left, $byName),
                self::substitute($expr->right, $byName),
            ),
            $expr instanceof FunctionExpr => new FunctionExpr(
                $expr->name,
                array_map(static fn (Expr $argument): Expr => self::substitute($argument, $byName), $expr->arguments),
                $expr->offset,
            ),
            default => $expr,
        };
    }

    /**
     * Decodes each row that might match and hands over its values in table
     * order, until $visitor returns false.
     *
     * @param list<SchemaEntry> $schema
     * @param callable(int $rowid, list<mixed> $values): bool $visitor
     */
    private function forEachRow(array $schema, SchemaEntry $table, CreateTable $definition, ?Expr $where, callable $visitor): void
    {
        $encoding = $this->database->textEncoding;
        $done = false;
        if ($definition->withoutRowid) {
            // The table is an index b-tree whose entries hold the primary key
            // columns first, then the other columns in table order.
            $order = $definition->primaryKey;
            foreach (array_keys($definition->columns) as $i) {
                if (!in_array($i, $order, true)) {
                    $order[] = $i;
                }
            }
            $this->btree->scanIndex($table->rootPage, function (string $payload) use ($order, $encoding, $visitor, &$done): void {
                if ($done) {
                    return;
                }
                $stored = Records::decode($payload, $encoding);
                $values = [];
                foreach ($order as $position => $column) {
                    $values[$column] = $stored[$position] ?? null;
                }
                ksort($values);
                $done = !$visitor(0, $values);
            });
            return;
        }
        $this->forEachCandidate($schema, $table, $definition, $where,
            function (int $rowid, string $payload) use ($encoding, $visitor, &$done): void {
                if (!$done) {
                    $done = !$visitor($rowid, Records::decode($payload, $encoding));
                }
            });
    }

    /**
     * Visits the rows that might match. With an index on a column the WHERE
     * clause pins to one value, that's only the rows the index points at.
     * Otherwise it's every row in the table.
     *
     * @param list<SchemaEntry> $schema
     * @param callable(int $rowid, string $payload): void $visitor
     */
    private function forEachCandidate(array $schema, SchemaEntry $table, CreateTable $definition, ?Expr $where, callable $visitor): void
    {
        foreach ($schema as $entry) {
            if ($entry->type !== 'index' || $entry->sql === null
                    || strcasecmp($entry->tableName, $table->tableName) !== 0) {
                continue; // indexes without SQL are SQLite's own, for UNIQUE constraints
            }
            try {
                $index = Sql::parseCreateIndex($entry->sql);
            } catch (InvalidArgumentException) {
                continue; // an index on an expression, which the parser doesn't follow
            }
            $column = Row::indexOf($definition, $index->columns[0]);
            $key = $index->partial || !$index->searchable || $column < 0
                ? null
                : self::equalityKey($where, $index->columns[0], $definition->affinity($column));
            if ($key === null) {
                continue;
            }
            $rowids = [];
            $this->btree->searchIndex($entry->rootPage, $key, function (int $rowid) use (&$rowids): void {
                $rowids[] = $rowid;
            });
            foreach ($rowids as $rowid) {
                $payload = $this->btree->findRow($table->rootPage, $rowid);
                if ($payload !== null) {
                    $visitor($rowid, $payload);
                }
            }
            return;
        }
        $this->btree->scanTable($table->rootPage, $visitor);
    }

    /**
     * If every matching row must have column = some literal, returns that
     * literal, converted to the column's affinity as the comparison would.
     * That holds for "column = literal" on its own, or as one side of an AND.
     */
    private static function equalityKey(?Expr $where, string $column, Affinity $affinity): int|float|string|null
    {
        if (!$where instanceof BinaryExpr) {
            return null;
        }
        if ($where->operator === 'AND') {
            return self::equalityKey($where->left, $column, $affinity)
                ?? self::equalityKey($where->right, $column, $affinity);
        }
        if ($where->operator !== '=') {
            return null;
        }
        foreach ([[$where->left, $where->right], [$where->right, $where->left]] as [$side, $other]) {
            if ($side instanceof ColumnExpr && strcasecmp($side->name, $column) === 0
                    && $other instanceof LiteralExpr && $other->value !== null) {
                return Values::applyAffinity($other->value, $affinity);
            }
        }
        return null;
    }

    /**
     * @param list<Expr> $columns
     * @return list<Expr>
     */
    private static function expandStar(array $columns, CreateTable $definition): array
    {
        $expanded = [];
        foreach ($columns as $column) {
            if ($column instanceof StarExpr) {
                foreach ($definition->columns as $name) {
                    $expanded[] = new ColumnExpr($name);
                }
            } else {
                $expanded[] = $column;
            }
        }
        return $expanded;
    }

    private static function checkColumns(Expr $expr, CreateTable $definition): void
    {
        if ($expr instanceof ColumnExpr) {
            if (Row::indexOf($definition, $expr->name) < 0
                    && ($definition->withoutRowid || !self::isRowidName($expr->name))) {
                throw new QueryException("no such column: $expr->name", $expr->offset);
            }
        } elseif ($expr instanceof BinaryExpr) {
            self::checkColumns($expr->left, $definition);
            self::checkColumns($expr->right, $definition);
        } elseif ($expr instanceof FunctionExpr) {
            $arity = self::FUNCTIONS[$expr->name] ?? throw new QueryException("no such function: $expr->name", $expr->offset);
            if (count($expr->arguments) !== $arity) {
                throw new QueryException("wrong number of arguments to function $expr->name()", $expr->offset);
            }
            foreach ($expr->arguments as $argument) {
                self::checkColumns($argument, $definition);
            }
        }
    }

    private static function isRowidName(string $name): bool
    {
        return in_array(strtolower($name), ['rowid', 'oid', '_rowid_'], true);
    }

    /** Booleans come out as 1, 0 or null (unknown), as in SQL. */
    private static function evaluate(Expr $expr, Row $row): int|float|string|Blob|null
    {
        if ($expr instanceof ColumnExpr) {
            return $row->get($expr->name);
        }
        if ($expr instanceof LiteralExpr) {
            return $expr->value;
        }
        if ($expr instanceof FunctionExpr) {
            return self::call($expr->name, self::evaluate($expr->arguments[0], $row));
        }
        if (!$expr instanceof BinaryExpr) {
            throw new LogicException("can't evaluate " . $expr::class . ' per row');
        }
        switch ($expr->operator) {
            case 'AND':
                $a = self::evaluate($expr->left, $row);
                if ($a !== null && !self::isTrue($a)) {
                    return 0;
                }
                $b = self::evaluate($expr->right, $row);
                if ($b !== null && !self::isTrue($b)) {
                    return 0;
                }
                return $a === null || $b === null ? null : 1;
            case 'OR':
                $a = self::evaluate($expr->left, $row);
                if (self::isTrue($a)) {
                    return 1;
                }
                $b = self::evaluate($expr->right, $row);
                if (self::isTrue($b)) {
                    return 1;
                }
                return $a === null || $b === null ? null : 0;
            default:
                [$a, $b] = Values::applyComparisonAffinity(
                    self::evaluate($expr->left, $row),
                    self::affinity($expr->left, $row->definition),
                    self::evaluate($expr->right, $row),
                    self::affinity($expr->right, $row->definition),
                );
                return self::compare($expr->operator, $a, $b);
        }
    }

    /** A column has the affinity its declared type gives it. Anything else has none. */
    private static function affinity(Expr $expr, CreateTable $definition): Affinity
    {
        if (!$expr instanceof ColumnExpr) {
            return Affinity::None;
        }
        $index = Row::indexOf($definition, $expr->name);
        return $index < 0 || $index === $definition->rowidAlias ? Affinity::Integer : $definition->affinity($index);
    }

    private static function call(string $function, int|float|string|Blob|null $value): int|string|null
    {
        if ($function === 'typeof') {
            return match (true) {
                $value === null => 'null',
                is_int($value) => 'integer',
                is_float($value) => 'real',
                is_string($value) => 'text',
                default => 'blob',
            };
        }
        if ($value === null) {
            return null;
        }
        if ($value instanceof Blob && $function === 'length') {
            return strlen($value->bytes);
        }
        $text = Values::format($value);
        return match ($function) {
            // Characters, not bytes: count every byte that doesn't continue a UTF-8 sequence.
            'length' => preg_match_all('/[^\x80-\xBF]/', $text),
            // Like SQLite without ICU, these only change ASCII letters.
            'lower' => strtolower($text),
            'upper' => strtoupper($text),
            default => throw new LogicException("unknown function $function"),
        };
    }

    private static function compare(string $operator, mixed $a, mixed $b): ?int
    {
        if ($operator === 'IS' || $operator === 'IS NOT') {
            // Like = and !=, except that NULL is equal to NULL, and never unknown.
            $same = $a === null || $b === null ? $a === $b : Values::compare($a, $b) === 0;
            return $same === ($operator === 'IS') ? 1 : 0;
        }
        if ($a === null || $b === null) {
            return null; // anything compared with NULL is unknown
        }
        $comparison = Values::compare($a, $b);
        $result = match ($operator) {
            '=' => $comparison === 0,
            '!=' => $comparison !== 0,
            '<' => $comparison < 0,
            '<=' => $comparison <= 0,
            '>' => $comparison > 0,
            '>=' => $comparison >= 0,
            default => throw new LogicException("unknown operator $operator"),
        };
        return $result ? 1 : 0;
    }

    private static function isTrue(mixed $value): bool
    {
        return match (true) {
            is_int($value), is_float($value) => $value != 0,
            is_string($value) => (Values::parseFloat($value) ?? 0.0) != 0,
            default => false,
        };
    }
}
