import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.function.IntPredicate;

/**
 * A small backtracking regex engine. It understands literals, ., \d, \w, \s,
 * [classes], ^ and $, groups with |, the quantifiers * + ? {n} {n,} {n,m},
 * and backreferences like \1.
 *
 * Matching is continuation-passing: each piece of the pattern matches what it
 * can and then hands the rest of the line to "whatever comes next". When that
 * fails, the piece tries its next option. That gets greedy quantifiers and
 * backreferences right without any special cases.
 */
final class Regex {

    /** What to do once a piece has matched, given the position it stopped at. */
    private interface Continuation {
        boolean resume(int position);
    }

    private interface Node {
        boolean match(Attempt attempt, int position, Continuation next);
    }

    /** The state of one matching attempt: the text, plus what each group captured. */
    private static final class Attempt {
        final String text;
        final int[] groupStart;
        final int[] groupEnd;

        Attempt(String text, int groupCount) {
            this.text = text;
            this.groupStart = new int[groupCount + 1];
            this.groupEnd = new int[groupCount + 1];
            Arrays.fill(groupStart, -1);
        }
    }

    private final Node root;
    private final int groupCount;

    private Regex(Node root, int groupCount) {
        this.root = root;
        this.groupCount = groupCount;
    }

    static Regex compile(String pattern) {
        Parser parser = new Parser(pattern);
        Node root = parser.parseAlternation();
        if (parser.position < pattern.length()) {
            throw new IllegalArgumentException("Unmatched ) or \\)");
        }
        return new Regex(root, parser.groupCount);
    }

    /**
     * Finds the leftmost match that starts at or after from, and returns its
     * {start, end}, or null if there's none. Among matches starting at the same
     * place, the first one the pattern reaches wins, so quantifiers are greedy
     * and alternatives are tried left to right.
     */
    int[] find(String text, int from) {
        int[] end = new int[1];
        for (int start = from; start <= text.length(); start++) {
            Attempt attempt = new Attempt(text, groupCount);
            if (root.match(attempt, start, position -> {
                end[0] = position;
                return true;
            })) {
                return new int[] {start, end[0]};
            }
        }
        return null;
    }

    /** Anything that consumes exactly one character. */
    private record CharTest(IntPredicate accepts) implements Node {
        public boolean match(Attempt attempt, int position, Continuation next) {
            return position < attempt.text.length()
                    && accepts.test(attempt.text.charAt(position))
                    && next.resume(position + 1);
        }
    }

    private record StartOfLine() implements Node {
        public boolean match(Attempt attempt, int position, Continuation next) {
            return position == 0 && next.resume(position);
        }
    }

    private record EndOfLine() implements Node {
        public boolean match(Attempt attempt, int position, Continuation next) {
            return position == attempt.text.length() && next.resume(position);
        }
    }

    private record Sequence(List<Node> parts) implements Node {
        public boolean match(Attempt attempt, int position, Continuation next) {
            return matchFrom(0, attempt, position, next);
        }

        private boolean matchFrom(int index, Attempt attempt, int position, Continuation next) {
            if (index == parts.size()) {
                return next.resume(position);
            }
            return parts.get(index).match(attempt, position, after -> matchFrom(index + 1, attempt, after, next));
        }
    }

    private record Alternation(List<Node> options) implements Node {
        public boolean match(Attempt attempt, int position, Continuation next) {
            for (Node option : options) {
                if (option.match(attempt, position, next)) {
                    return true;
                }
            }
            return false;
        }
    }

    /** A (...) group, which remembers what it matched for backreferences. */
    private record Group(int number, Node body) implements Node {
        public boolean match(Attempt attempt, int position, Continuation next) {
            int previousStart = attempt.groupStart[number];
            int previousEnd = attempt.groupEnd[number];
            return body.match(attempt, position, after -> {
                attempt.groupStart[number] = position;
                attempt.groupEnd[number] = after;
                if (next.resume(after)) {
                    return true;
                }
                // This path failed, so what it captured mustn't leak into the next one we try.
                attempt.groupStart[number] = previousStart;
                attempt.groupEnd[number] = previousEnd;
                return false;
            });
        }
    }

    /** \1, \2 and so on: the exact text a group matched earlier. */
    private record Backreference(int number) implements Node {
        public boolean match(Attempt attempt, int position, Continuation next) {
            int start = attempt.groupStart[number];
            if (start < 0) {
                return false; // the group hasn't matched anything yet
            }
            int length = attempt.groupEnd[number] - start;
            return attempt.text.regionMatches(position, attempt.text, start, length)
                    && next.resume(position + length);
        }
    }

    /** body{min,max}, greedy: take as many as possible, then give them back one at a time. */
    private record Repeat(Node body, int min, int max) implements Node {
        public boolean match(Attempt attempt, int position, Continuation next) {
            return matchCount(0, attempt, position, next);
        }

        private boolean matchCount(int count, Attempt attempt, int position, Continuation next) {
            if (count < max && body.match(attempt, position, after ->
                    // A repetition that matched nothing would loop forever, so it only
                    // counts while we still owe the minimum.
                    (after != position || count < min) && matchCount(count + 1, attempt, after, next))) {
                return true;
            }
            return count >= min && next.resume(position);
        }
    }

    private static final class Parser {
        private final String pattern;
        int position;
        int groupCount;

        Parser(String pattern) {
            this.pattern = pattern;
        }

        /** a|b|c, up to a closing ) or the end of the pattern. */
        Node parseAlternation() {
            List<Node> options = new ArrayList<>();
            options.add(parseSequence());
            while (peek() == '|') {
                position++;
                options.add(parseSequence());
            }
            return options.size() == 1 ? options.get(0) : new Alternation(options);
        }

        private Node parseSequence() {
            List<Node> parts = new ArrayList<>();
            while (position < pattern.length() && peek() != '|' && peek() != ')') {
                parts.add(parseQuantifiers(parseAtom()));
            }
            return parts.size() == 1 ? parts.get(0) : new Sequence(parts);
        }

        private Node parseQuantifiers(Node atom) {
            while (position < pattern.length()) {
                char c = peek();
                if (c == '*') {
                    atom = new Repeat(atom, 0, Integer.MAX_VALUE);
                } else if (c == '+') {
                    atom = new Repeat(atom, 1, Integer.MAX_VALUE);
                } else if (c == '?') {
                    atom = new Repeat(atom, 0, 1);
                } else if (c == '{') {
                    int[] bounds = parseBraces();
                    if (bounds == null) {
                        return atom; // not a real quantifier, so the { stays as an ordinary character
                    }
                    atom = new Repeat(atom, bounds[0], bounds[1]);
                    continue;
                } else {
                    return atom;
                }
                position++;
            }
            return atom;
        }

        /** {n}, {n,} or {n,m}. Leaves the position alone and returns null if it's none of those. */
        private int[] parseBraces() {
            int cursor = position + 1;
            int min = 0;
            int digits = 0;
            while (cursor < pattern.length() && Character.isDigit(pattern.charAt(cursor))) {
                min = min * 10 + (pattern.charAt(cursor++) - '0');
                digits++;
            }
            if (digits == 0) {
                return null;
            }

            int max = min;
            if (cursor < pattern.length() && pattern.charAt(cursor) == ',') {
                cursor++;
                max = Integer.MAX_VALUE; // {n,} has no upper limit
                if (cursor < pattern.length() && Character.isDigit(pattern.charAt(cursor))) {
                    max = 0;
                    while (cursor < pattern.length() && Character.isDigit(pattern.charAt(cursor))) {
                        max = max * 10 + (pattern.charAt(cursor++) - '0');
                    }
                }
            }
            if (cursor >= pattern.length() || pattern.charAt(cursor) != '}') {
                return null;
            }
            if (max < min) {
                throw new IllegalArgumentException("Invalid content of \\{\\}");
            }
            position = cursor + 1;
            return new int[] {min, max};
        }

        private Node parseAtom() {
            char c = pattern.charAt(position++);
            switch (c) {
                case '(' -> {
                    int number = ++groupCount; // numbered by where the ( is, so outer groups come first
                    Node body = parseAlternation();
                    if (peek() != ')') {
                        throw new IllegalArgumentException("Unmatched ( or \\(");
                    }
                    position++;
                    return new Group(number, body);
                }
                case '[' -> {
                    return parseClass();
                }
                case '.' -> {
                    return new CharTest(ch -> ch != '\n');
                }
                case '^' -> {
                    return new StartOfLine();
                }
                case '$' -> {
                    return new EndOfLine();
                }
                case '\\' -> {
                    if (position >= pattern.length()) {
                        throw new IllegalArgumentException("Trailing backslash");
                    }
                    char escaped = pattern.charAt(position++);
                    if (escaped >= '1' && escaped <= '9') {
                        return new Backreference(escaped - '0');
                    }
                    IntPredicate shorthand = shorthandClass(escaped);
                    return new CharTest(shorthand != null ? shorthand : ch -> ch == escaped);
                }
                default -> {
                    return new CharTest(ch -> ch == c);
                }
            }
        }

        /** [abc], [^abc], [a-z0-9_], and \d or \w inside the brackets. */
        private Node parseClass() {
            boolean negated = peek() == '^';
            if (negated) {
                position++;
            }

            List<IntPredicate> members = new ArrayList<>();
            boolean first = true;
            while (true) {
                if (position >= pattern.length()) {
                    throw new IllegalArgumentException("Unmatched [, [^, [:, [., or [=");
                }
                char c = pattern.charAt(position++);
                if (c == ']' && !first) {
                    break; // a ] straight after [ or [^ is just a character
                }
                first = false;

                if (c == '\\' && position < pattern.length()) {
                    char escaped = pattern.charAt(position++);
                    IntPredicate shorthand = shorthandClass(escaped);
                    members.add(shorthand != null ? shorthand : ch -> ch == escaped);
                } else if (peek() == '-' && position + 1 < pattern.length() && pattern.charAt(position + 1) != ']') {
                    char to = pattern.charAt(position + 1);
                    position += 2;
                    members.add(ch -> ch >= c && ch <= to);
                } else {
                    members.add(ch -> ch == c);
                }
            }

            IntPredicate inClass = ch -> members.stream().anyMatch(member -> member.test(ch));
            return new CharTest(negated ? inClass.negate() : inClass);
        }

        private static IntPredicate shorthandClass(char letter) {
            // ASCII only, like grep in the C locale: \w doesn't cover accented letters.
            IntPredicate digit = ch -> ch >= '0' && ch <= '9';
            IntPredicate word = ch -> ch == '_' || digit.test(ch) || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z');
            IntPredicate space = ch -> ch == ' ' || (ch >= 0x09 && ch <= 0x0D); // tab, newline, vertical tab, form feed, return
            return switch (letter) {
                case 'd' -> digit;
                case 'D' -> digit.negate();
                case 'w' -> word;
                case 'W' -> word.negate();
                case 's' -> space;
                case 'S' -> space.negate();
                default -> null;
            };
        }

        private char peek() {
            return position < pattern.length() ? pattern.charAt(position) : '\0';
        }
    }
}
