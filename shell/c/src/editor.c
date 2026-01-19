/*
 * A small stand-in for readline: typing, cursor keys, history and TAB completion.
 * The line is kept as UTF-8 bytes; the cursor always sits on a character boundary.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

#include "shell.h"

enum {
    CTRL_A = 1,
    CTRL_C = 3,
    CTRL_D = 4,
    CTRL_E = 5,
    BACKSPACE = 8,
    TAB = 9,
    NEWLINE = 10,
    RETURN = 13,
    CTRL_U = 21,
    ESCAPE = 27,
    DELETE = 127,
};

/* Raw mode only matters when stdin is a terminal; otherwise it's left alone. */
static struct termios original;
static bool have_terminal = false;

void editor_init(void) { have_terminal = isatty(STDIN_FILENO) && tcgetattr(STDIN_FILENO, &original) == 0; }

static void enter_raw_mode(void) {
    if (!have_terminal) return;
    struct termios raw = original;
    /* Without ISIG, Ctrl-C reaches us as a plain byte and can clear the line. Output
       processing stays on, so "\n" still returns to the first column. */
    raw.c_lflag &= ~(tcflag_t)(ICANON | ECHO | ISIG);
    raw.c_cc[VMIN] = 1;
    raw.c_cc[VTIME] = 0;
    tcsetattr(STDIN_FILENO, TCSANOW, &raw);
}

void editor_restore_terminal(void) {
    if (have_terminal) tcsetattr(STDIN_FILENO, TCSANOW, &original);
}

/* One byte straight from the descriptor, or -1 at end of input. Buffering could
   swallow input meant for the program the user is about to run. */
static int read_byte(void) {
    unsigned char byte;
    while (true) {
        ssize_t n = read(STDIN_FILENO, &byte, 1);
        if (n == 1) return byte;
        if (n < 0 && errno == EINTR) continue;
        return -1;
    }
}

typedef struct {
    const char *prompt;
    Str line;
    size_t cursor; /* a byte offset */
} Editor;

static bool is_continuation(char c) { return ((unsigned char)c & 0xC0) == 0x80; }

/* The number of characters (terminal columns, for our purposes) in line[from, to). */
static size_t columns(const Str *line, size_t from, size_t to) {
    size_t count = 0;
    for (size_t i = from; i < to; i++) {
        if (!is_continuation(line->data[i])) count++;
    }
    return count;
}

static void write_left(size_t n) {
    if (n > 0) fdprintf(STDOUT_FILENO, "\x1b[%zuD", n);
}

static void redraw(Editor *e) {
    fdprintf(STDOUT_FILENO, "\r\x1b[K%s%s", e->prompt, e->line.data);
    write_left(columns(&e->line, e->cursor, e->line.len));
}

static void replace_line(Editor *e, const char *text) {
    str_clear(&e->line);
    str_append(&e->line, text);
    e->cursor = e->line.len;
    redraw(e);
}

static void move_cursor(Editor *e, size_t position) {
    if (position < e->cursor) {
        write_left(columns(&e->line, position, e->cursor));
    } else if (position > e->cursor) {
        fdprintf(STDOUT_FILENO, "\x1b[%zuC", columns(&e->line, e->cursor, position));
    }
    e->cursor = position;
}

static size_t previous_boundary(const Editor *e) {
    size_t i = e->cursor;
    while (i > 0 && is_continuation(e->line.data[--i])) {
    }
    return i;
}

static size_t next_boundary(const Editor *e) {
    size_t i = e->cursor;
    if (i < e->line.len) i++;
    while (i < e->line.len && is_continuation(e->line.data[i])) i++;
    return i;
}

static void insert(Editor *e, const char *text, size_t len) {
    str_insert(&e->line, e->cursor, text, len);
    e->cursor += len;
    write_all(STDOUT_FILENO, text, len);
    write_str(STDOUT_FILENO, e->line.data + e->cursor);
    write_left(columns(&e->line, e->cursor, e->line.len));
}

static void delete_before_cursor(Editor *e) {
    if (e->cursor == 0) return;
    size_t start = previous_boundary(e);
    str_erase(&e->line, start, e->cursor - start);
    e->cursor = start;
    write_str(STDOUT_FILENO, "\b");
    write_str(STDOUT_FILENO, e->line.data + e->cursor);
    write_str(STDOUT_FILENO, " ");
    write_left(columns(&e->line, e->cursor, e->line.len) + 1);
}

static void delete_at_cursor(Editor *e) {
    if (e->cursor == e->line.len) return;
    str_erase(&e->line, e->cursor, next_boundary(e) - e->cursor);
    write_str(STDOUT_FILENO, e->line.data + e->cursor);
    write_str(STDOUT_FILENO, " ");
    write_left(columns(&e->line, e->cursor, e->line.len) + 1);
}

static void complete(Shell *sh, Editor *e, bool second_tab_in_a_row) {
    Completion completion = complete_line(sh, e->line.data, e->cursor);
    if (completion.replacement) {
        str_erase(&e->line, completion.word_start, e->cursor - completion.word_start);
        size_t len = strlen(completion.replacement);
        str_insert(&e->line, completion.word_start, completion.replacement, len);
        e->cursor = completion.word_start + len;
        redraw(e);
    } else if (second_tab_in_a_row && completion.choices.len > 0) {
        write_str(STDOUT_FILENO, "\n");
        for (size_t i = 0; i < completion.choices.len; i++) {
            if (i > 0) write_str(STDOUT_FILENO, "  ");
            write_str(STDOUT_FILENO, completion.choices.items[i]);
        }
        write_str(STDOUT_FILENO, "\n");
        redraw(e);
    } else {
        write_str(STDOUT_FILENO, "\a");
    }
    free_completion(&completion);
}

static char *edit(Shell *sh, Editor *e) {
    StrVec *entries = &sh->history.entries;
    size_t position = entries->len;
    char *unfinished = xstrdup("");
    bool previous_was_tab = false;
    char *result = NULL;

    while (true) {
        int key = read_byte();
        if (key < 0) {
            if (e->line.len > 0) result = str_take(&e->line);
            break;
        }
        if (key == NEWLINE || key == RETURN) {
            write_str(STDOUT_FILENO, "\n");
            result = str_take(&e->line);
            break;
        }
        switch (key) {
        case TAB:
            complete(sh, e, previous_was_tab);
            break;
        case BACKSPACE:
        case DELETE:
            delete_before_cursor(e);
            break;
        case ESCAPE:
            if (read_byte() != '[') break;
            switch (read_byte()) {
            case 'A':
                if (position > 0) {
                    if (position == entries->len) {
                        free(unfinished);
                        unfinished = xstrdup(e->line.data);
                    }
                    position--;
                    replace_line(e, entries->items[position]);
                }
                break;
            case 'B':
                if (position < entries->len) {
                    position++;
                    replace_line(e, position == entries->len ? unfinished : entries->items[position]);
                }
                break;
            case 'C':
                move_cursor(e, next_boundary(e));
                break;
            case 'D':
                move_cursor(e, previous_boundary(e));
                break;
            case 'H':
                move_cursor(e, 0);
                break;
            case 'F':
                move_cursor(e, e->line.len);
                break;
            case '3':
                read_byte(); /* the ~ that ends the Delete key's sequence */
                delete_at_cursor(e);
                break;
            default:
                break;
            }
            break;
        case CTRL_A:
            move_cursor(e, 0);
            break;
        case CTRL_E:
            move_cursor(e, e->line.len);
            break;
        case CTRL_U:
            str_erase(&e->line, 0, e->cursor);
            e->cursor = 0;
            redraw(e);
            break;
        case CTRL_C:
            fdprintf(STDOUT_FILENO, "^C\n%s", e->prompt);
            str_clear(&e->line);
            e->cursor = 0;
            position = entries->len;
            free(unfinished);
            unfinished = xstrdup("");
            break;
        case CTRL_D:
            if (e->line.len == 0) {
                write_str(STDOUT_FILENO, "\n");
                free(unfinished);
                return NULL;
            }
            delete_at_cursor(e);
            break;
        default:
            if (key >= 0x20) {
                /* Non-ASCII characters arrive as several bytes; the first says how many. */
                char bytes[4] = {(char)key};
                size_t extra = key >= 0xF0 ? 3 : key >= 0xE0 ? 2 : key >= 0xC0 ? 1 : 0;
                size_t len = 1;
                for (size_t i = 0; i < extra; i++) {
                    int next = read_byte();
                    if (next >= 0) bytes[len++] = (char)next;
                }
                insert(e, bytes, len);
            }
        }
        previous_was_tab = key == TAB;
    }
    free(unfinished);
    return result;
}

char *read_line(Shell *sh, const char *prompt) {
    Editor e = {.prompt = prompt};
    str_init(&e.line);
    /* Go raw before showing the prompt, so nothing typed straight away gets echoed by
       the terminal behind our back. */
    enter_raw_mode();
    write_str(STDOUT_FILENO, prompt);
    char *line = edit(sh, &e);
    editor_restore_terminal();
    str_free(&e.line);
    return line;
}
