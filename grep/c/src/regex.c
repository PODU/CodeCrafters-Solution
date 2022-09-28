#include "regex.h"

#include <limits.h>
#include <setjmp.h>
#include <stdlib.h>
#include <string.h>

/*
 * The pattern becomes a tree of nodes. Matching is continuation-passing: each
 * node matches its piece of the text and then calls "whatever comes next" on
 * the rest. If that fails, the node tries its next option. C has no closures,
 * so "whatever comes next" is a linked list of Cont frames living on the stack.
 */

enum NodeKind { NODE_CHAR, NODE_START, NODE_END, NODE_SEQ, NODE_ALT, NODE_GROUP, NODE_BACKREF, NODE_REPEAT };
enum ItemKind { ITEM_RANGE, ITEM_SHORTHAND };

typedef struct {
    enum ItemKind kind;
    uint32_t lo, hi; /* a range lo..hi, or for a shorthand, its letter in lo */
} ClassItem;

typedef struct Node Node;
struct Node {
    enum NodeKind kind;
    Node *allocated_next; /* every node, for regex_free */

    /* NODE_CHAR */
    int any; /* . */
    int negated;
    ClassItem *items;
    size_t item_count;

    /* NODE_SEQ, NODE_ALT */
    Node **children;
    size_t child_count;

    /* NODE_GROUP, NODE_BACKREF */
    int number;

    /* NODE_GROUP, NODE_REPEAT */
    Node *body;
    int min, max;
};

struct Regex {
    Node *root;
    Node *nodes;
    int group_count;
};

typedef struct {
    const uint32_t *pattern;
    size_t length;
    size_t position;
    int group_count;
    Regex *regex;
    const char *error;
    jmp_buf on_error;
} Parser;

static void fail(Parser *p, const char *message) {
    p->error = message;
    longjmp(p->on_error, 1);
}

static void *allocate(Parser *p, size_t size) {
    void *memory = calloc(1, size);
    if (memory == NULL) {
        fail(p, "Memory exhausted");
    }
    return memory;
}

static Node *new_node(Parser *p, enum NodeKind kind) {
    Node *node = allocate(p, sizeof(Node));
    node->kind = kind;
    node->allocated_next = p->regex->nodes;
    p->regex->nodes = node;
    return node;
}

static void add_child(Parser *p, Node *parent, Node *child) {
    Node **grown = realloc(parent->children, (parent->child_count + 1) * sizeof(Node *));
    if (grown == NULL) {
        fail(p, "Memory exhausted");
    }
    parent->children = grown;
    parent->children[parent->child_count++] = child;
}

static void add_item(Parser *p, Node *node, enum ItemKind kind, uint32_t lo, uint32_t hi) {
    ClassItem *grown = realloc(node->items, (node->item_count + 1) * sizeof(ClassItem));
    if (grown == NULL) {
        fail(p, "Memory exhausted");
    }
    node->items = grown;
    node->items[node->item_count].kind = kind;
    node->items[node->item_count].lo = lo;
    node->items[node->item_count].hi = hi;
    node->item_count++;
}

static uint32_t peek(const Parser *p) {
    return p->position < p->length ? p->pattern[p->position] : 0;
}

static int is_shorthand(uint32_t letter) {
    return letter == 'd' || letter == 'D' || letter == 'w' || letter == 'W' || letter == 's' || letter == 'S';
}

static Node *literal(Parser *p, uint32_t c) {
    Node *node = new_node(p, NODE_CHAR);
    add_item(p, node, ITEM_RANGE, c, c);
    return node;
}

static Node *parse_alternation(Parser *p);

/* {n}, {n,} or {n,m}. Leaves the position alone and returns 0 if it's none of those. */
static int parse_braces(Parser *p, int *min, int *max) {
    size_t cursor = p->position + 1;
    int digits = 0;
    *min = 0;
    while (cursor < p->length && p->pattern[cursor] >= '0' && p->pattern[cursor] <= '9') {
        if (*min < 100000000) {
            *min = *min * 10 + (int)(p->pattern[cursor] - '0');
        }
        cursor++;
        digits++;
    }
    if (digits == 0) {
        return 0;
    }
    *max = *min;
    if (cursor < p->length && p->pattern[cursor] == ',') {
        cursor++;
        *max = INT_MAX; /* {n,} has no upper limit */
        if (cursor < p->length && p->pattern[cursor] >= '0' && p->pattern[cursor] <= '9') {
            *max = 0;
            while (cursor < p->length && p->pattern[cursor] >= '0' && p->pattern[cursor] <= '9') {
                if (*max < 100000000) {
                    *max = *max * 10 + (int)(p->pattern[cursor] - '0');
                }
                cursor++;
            }
        }
    }
    if (cursor >= p->length || p->pattern[cursor] != '}') {
        return 0;
    }
    if (*max < *min) {
        fail(p, "Invalid content of \\{\\}");
    }
    p->position = cursor + 1;
    return 1;
}

static Node *repeat(Parser *p, Node *body, int min, int max) {
    Node *node = new_node(p, NODE_REPEAT);
    node->body = body;
    node->min = min;
    node->max = max;
    return node;
}

static Node *parse_quantifiers(Parser *p, Node *atom) {
    while (p->position < p->length) {
        uint32_t c = peek(p);
        if (c == '*') {
            atom = repeat(p, atom, 0, INT_MAX);
        } else if (c == '+') {
            atom = repeat(p, atom, 1, INT_MAX);
        } else if (c == '?') {
            atom = repeat(p, atom, 0, 1);
        } else if (c == '{') {
            int min, max;
            if (!parse_braces(p, &min, &max)) {
                return atom; /* not a real quantifier, so the { stays an ordinary character */
            }
            atom = repeat(p, atom, min, max);
            continue;
        } else {
            return atom;
        }
        p->position++;
    }
    return atom;
}

/* [abc], [^abc], [a-z0-9_], and \d or \w inside the brackets. */
static Node *parse_class(Parser *p) {
    Node *node = new_node(p, NODE_CHAR);
    int first = 1;
    if (peek(p) == '^') {
        node->negated = 1;
        p->position++;
    }
    for (;;) {
        uint32_t c;
        if (p->position >= p->length) {
            fail(p, "Unmatched [, [^, [:, [., or [=");
        }
        c = p->pattern[p->position++];
        if (c == ']' && !first) {
            break; /* a ] straight after [ or [^ is just a character */
        }
        first = 0;

        if (c == '\\' && p->position < p->length) {
            uint32_t escaped = p->pattern[p->position++];
            add_item(p, node, is_shorthand(escaped) ? ITEM_SHORTHAND : ITEM_RANGE, escaped, escaped);
        } else if (peek(p) == '-' && p->position + 1 < p->length && p->pattern[p->position + 1] != ']') {
            uint32_t to = p->pattern[p->position + 1];
            p->position += 2;
            add_item(p, node, ITEM_RANGE, c, to);
        } else {
            add_item(p, node, ITEM_RANGE, c, c);
        }
    }
    return node;
}

static Node *parse_atom(Parser *p) {
    uint32_t c = p->pattern[p->position++];
    Node *node;
    switch (c) {
    case '(':
        node = new_node(p, NODE_GROUP);
        node->number = ++p->group_count; /* numbered by where the ( is, so outer groups come first */
        node->body = parse_alternation(p);
        if (peek(p) != ')') {
            fail(p, "Unmatched ( or \\(");
        }
        p->position++;
        return node;
    case '[':
        return parse_class(p);
    case '.':
        node = new_node(p, NODE_CHAR);
        node->any = 1;
        return node;
    case '^':
        return new_node(p, NODE_START);
    case '$':
        return new_node(p, NODE_END);
    case '\\': {
        uint32_t escaped;
        if (p->position >= p->length) {
            fail(p, "Trailing backslash");
        }
        escaped = p->pattern[p->position++];
        if (escaped >= '1' && escaped <= '9') {
            node = new_node(p, NODE_BACKREF);
            node->number = (int)(escaped - '0');
            return node;
        }
        if (is_shorthand(escaped)) {
            node = new_node(p, NODE_CHAR);
            add_item(p, node, ITEM_SHORTHAND, escaped, escaped);
            return node;
        }
        return literal(p, escaped); /* \b, \. and friends are just the character */
    }
    default:
        return literal(p, c);
    }
}

static Node *parse_sequence(Parser *p) {
    Node *sequence = new_node(p, NODE_SEQ);
    while (p->position < p->length && peek(p) != '|' && peek(p) != ')') {
        add_child(p, sequence, parse_quantifiers(p, parse_atom(p)));
    }
    return sequence->child_count == 1 ? sequence->children[0] : sequence;
}

/* a|b|c, up to a closing ) or the end of the pattern. */
static Node *parse_alternation(Parser *p) {
    Node *first = parse_sequence(p);
    Node *alternation;
    if (peek(p) != '|') {
        return first;
    }
    alternation = new_node(p, NODE_ALT);
    add_child(p, alternation, first);
    while (peek(p) == '|') {
        p->position++;
        add_child(p, alternation, parse_sequence(p));
    }
    return alternation;
}

Regex *regex_compile(const uint32_t *pattern, size_t length, const char **error) {
    /* The parser lives on the heap and p never changes after setjmp, so everything
       reached through it is still valid after a longjmp. */
    Parser *p = calloc(1, sizeof(Parser));
    Regex *compiled;
    if (p == NULL || (p->regex = calloc(1, sizeof(Regex))) == NULL) {
        free(p);
        *error = "Memory exhausted";
        return NULL;
    }
    p->pattern = pattern;
    p->length = length;
    if (setjmp(p->on_error) != 0) {
        *error = p->error;
        regex_free(p->regex);
        free(p);
        return NULL;
    }
    p->regex->root = parse_alternation(p);
    if (p->position < p->length) {
        fail(p, "Unmatched ) or \\)");
    }
    p->regex->group_count = p->group_count;
    compiled = p->regex;
    free(p);
    return compiled;
}

void regex_free(Regex *regex) {
    Node *node;
    if (regex == NULL) {
        return;
    }
    node = regex->nodes;
    while (node != NULL) {
        Node *next = node->allocated_next;
        free(node->items);
        free(node->children);
        free(node);
        node = next;
    }
    free(regex);
}

/* ASCII only, like grep in the C locale: \w doesn't cover accented letters. */
static int shorthand_matches(uint32_t letter, uint32_t ch) {
    int digit = ch >= '0' && ch <= '9';
    int word = digit || ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z');
    int space = ch == ' ' || (ch >= 0x09 && ch <= 0x0D);
    switch (letter) {
    case 'd': return digit;
    case 'D': return !digit;
    case 'w': return word;
    case 'W': return !word;
    case 's': return space;
    case 'S': return !space;
    default: return 0;
    }
}

static int char_matches(const Node *node, uint32_t ch) {
    int inside = 0;
    size_t i;
    if (node->any) {
        return ch != '\n';
    }
    for (i = 0; i < node->item_count && !inside; i++) {
        const ClassItem *item = &node->items[i];
        inside = item->kind == ITEM_RANGE ? (ch >= item->lo && ch <= item->hi) : shorthand_matches(item->lo, ch);
    }
    return node->negated ? !inside : inside;
}

/* One matching attempt: the text, plus what each group captured. */
typedef struct {
    const uint32_t *text;
    size_t length;
    int group_count;
    long *group_start; /* -1 while the group hasn't matched */
    long *group_end;
    size_t end;
} Matcher;

enum ContKind { CONT_SEQ, CONT_REPEAT, CONT_GROUP };

/* What to do once a piece has matched. */
typedef struct Cont {
    enum ContKind kind;
    const Node *node;
    size_t index; /* CONT_SEQ: the next part of the sequence */
    int count;    /* CONT_REPEAT: repetitions before this one */
    size_t start; /* CONT_REPEAT, CONT_GROUP: where this piece started */
    const struct Cont *next;
} Cont;

static int match(Matcher *m, const Node *node, size_t position, const Cont *next);
static int match_sequence(Matcher *m, const Node *node, size_t index, size_t position, const Cont *next);
static int match_repeat(Matcher *m, const Node *node, int count, size_t position, const Cont *next);

static int resume(Matcher *m, const Cont *k, size_t position) {
    if (k == NULL) {
        m->end = position;
        return 1;
    }
    switch (k->kind) {
    case CONT_SEQ:
        return match_sequence(m, k->node, k->index, position, k->next);
    case CONT_REPEAT:
        /* A repetition that matched nothing would loop forever, so it only counts while we still owe the minimum. */
        return (position != k->start || k->count < k->node->min) &&
               match_repeat(m, k->node, k->count + 1, position, k->next);
    case CONT_GROUP: {
        int number = k->node->number;
        long previous_start = m->group_start[number];
        long previous_end = m->group_end[number];
        m->group_start[number] = (long)k->start;
        m->group_end[number] = (long)position;
        if (resume(m, k->next, position)) {
            return 1;
        }
        /* This path failed, so what it captured mustn't leak into the next one we try. */
        m->group_start[number] = previous_start;
        m->group_end[number] = previous_end;
        return 0;
    }
    }
    return 0;
}

static int match_sequence(Matcher *m, const Node *node, size_t index, size_t position, const Cont *next) {
    Cont k;
    if (index == node->child_count) {
        return resume(m, next, position);
    }
    k.kind = CONT_SEQ;
    k.node = node;
    k.index = index + 1;
    k.count = 0;
    k.start = position;
    k.next = next;
    return match(m, node->children[index], position, &k);
}

/* Greedy: take as many as possible, then give them back one at a time. */
static int match_repeat(Matcher *m, const Node *node, int count, size_t position, const Cont *next) {
    if (count < node->max) {
        Cont k;
        k.kind = CONT_REPEAT;
        k.node = node;
        k.index = 0;
        k.count = count;
        k.start = position;
        k.next = next;
        if (match(m, node->body, position, &k)) {
            return 1;
        }
    }
    return count >= node->min && resume(m, next, position);
}

static int match(Matcher *m, const Node *node, size_t position, const Cont *next) {
    switch (node->kind) {
    case NODE_CHAR:
        return position < m->length && char_matches(node, m->text[position]) && resume(m, next, position + 1);
    case NODE_START:
        return position == 0 && resume(m, next, position);
    case NODE_END:
        return position == m->length && resume(m, next, position);
    case NODE_SEQ:
        return match_sequence(m, node, 0, position, next);
    case NODE_ALT: {
        size_t i;
        for (i = 0; i < node->child_count; i++) {
            if (match(m, node->children[i], position, next)) {
                return 1;
            }
        }
        return 0;
    }
    case NODE_GROUP: {
        Cont k;
        k.kind = CONT_GROUP;
        k.node = node;
        k.index = 0;
        k.count = 0;
        k.start = position;
        k.next = next;
        return match(m, node->body, position, &k);
    }
    case NODE_BACKREF: {
        size_t start, length;
        if (node->number > m->group_count || m->group_start[node->number] < 0) {
            return 0; /* the group hasn't matched anything yet */
        }
        start = (size_t)m->group_start[node->number];
        length = (size_t)m->group_end[node->number] - start;
        if (length > m->length - position ||
            memcmp(m->text + position, m->text + start, length * sizeof(uint32_t)) != 0) {
            return 0;
        }
        return resume(m, next, position + length);
    }
    case NODE_REPEAT:
        return match_repeat(m, node, 0, position, next);
    }
    return 0;
}

int regex_find(const Regex *regex, const uint32_t *text, size_t length, size_t from,
               size_t *start, size_t *end) {
    Matcher m;
    size_t groups = (size_t)regex->group_count + 1;
    size_t position;
    int found = 0;

    m.text = text;
    m.length = length;
    m.group_count = regex->group_count;
    m.group_start = malloc(groups * sizeof(long));
    m.group_end = malloc(groups * sizeof(long));
    m.end = 0;
    if (m.group_start == NULL || m.group_end == NULL) {
        free(m.group_start);
        free(m.group_end);
        return 0;
    }
    for (position = from; position <= length && !found; position++) {
        size_t g;
        for (g = 0; g < groups; g++) {
            m.group_start[g] = -1;
            m.group_end[g] = -1;
        }
        if (match(&m, regex->root, position, NULL)) {
            *start = position;
            *end = m.end;
            found = 1;
        }
    }
    free(m.group_start);
    free(m.group_end);
    return found;
}

size_t utf8_decode(const unsigned char *bytes, size_t n, uint32_t *out, size_t *offsets) {
    size_t i = 0, count = 0;
    while (i < n) {
        unsigned char b = bytes[i];
        uint32_t cp = b, min = 0;
        size_t length = 1, j;
        int valid = 1;

        if (b >= 0x80) {
            if ((b & 0xE0) == 0xC0) {
                length = 2, cp = b & 0x1F, min = 0x80;
            } else if ((b & 0xF0) == 0xE0) {
                length = 3, cp = b & 0x0F, min = 0x800;
            } else if ((b & 0xF8) == 0xF0) {
                length = 4, cp = b & 0x07, min = 0x10000;
            } else {
                valid = 0;
            }
            if (valid && i + length > n) {
                valid = 0;
            }
            for (j = 1; valid && j < length; j++) {
                if ((bytes[i + j] & 0xC0) != 0x80) {
                    valid = 0;
                } else {
                    cp = (cp << 6) | (bytes[i + j] & 0x3F);
                }
            }
            if (valid && (cp < min || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF))) {
                valid = 0;
            }
            if (!valid) {
                cp = 0x110000u + b;
                length = 1;
            }
        }
        if (offsets != NULL) {
            offsets[count] = i;
        }
        out[count++] = cp;
        i += length;
    }
    if (offsets != NULL) {
        offsets[count] = n;
    }
    return count;
}
