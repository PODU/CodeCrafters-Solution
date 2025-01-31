#include "common.h"

#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#else
#include <pthread.h>
#endif

#include "ast.h"
#include "interpreter.h"
#include "numbers.h"
#include "object.h"
#include "parser.h"
#include "reporter.h"
#include "resolver.h"
#include "scanner.h"

/* Same exit codes as the book's jlox, which got them from sysexits.h. */
#define SYNTAX_ERROR 65
#define RUNTIME_ERROR 70

static char *read_file(const char *path, size_t *length) {
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        return NULL;
    }
    StrBuf sb = {0};
    char chunk[65536];
    size_t n;
    while ((n = fread(chunk, 1, sizeof chunk, file)) > 0) {
        sb_append(&sb, chunk, n);
    }
    fclose(file);
    if (sb.data == NULL) {
        sb_append(&sb, "", 0);
    }
    *length = sb.length;
    return sb.data;
}

static int tokenize(const char *source, size_t length) {
    TokenArray tokens = scan_tokens(source, length);
    StrBuf sb = {0};
    for (int i = 0; i < tokens.count; i++) {
        Token *token = &tokens.items[i];
        sb.length = 0;
        sb_puts(&sb, token_type_name(token->type));
        sb_putc(&sb, ' ');
        sb_append(&sb, token->lexeme, token->lexeme_length);
        sb_putc(&sb, ' ');
        if (token->type == TOKEN_STRING) {
            sb_append(&sb, token->string, token->string_length);
        } else if (token->type == TOKEN_NUMBER) {
            char buffer[NUMBER_BUFFER_SIZE];
            number_literal(token->number, buffer);
            sb_puts(&sb, buffer);
        } else {
            sb_puts(&sb, "null");
        }
        sb_putc(&sb, '\n');
        fwrite(sb.data, 1, sb.length, stdout);
    }
    return had_error ? SYNTAX_ERROR : 0;
}

static int parse(const char *source, size_t length) {
    TokenArray tokens = scan_tokens(source, length);
    Expr *expr = parse_expression(&tokens);
    if (had_error) {
        return SYNTAX_ERROR;
    }
    StrBuf sb = {0};
    ast_print(&sb, expr);
    sb_putc(&sb, '\n');
    fwrite(sb.data, 1, sb.length, stdout);
    return 0;
}

static int evaluate(const char *source, size_t length) {
    TokenArray tokens = scan_tokens(source, length);
    Expr *expr = parse_expression(&tokens);
    if (had_error) {
        return SYNTAX_ERROR;
    }
    interpreter_init();
    Value value = interpret_expression(expr); /* exits with 70 on a runtime error */
    StrBuf sb = {0};
    if (value.type == VAL_NUMBER) {
        char buffer[NUMBER_BUFFER_SIZE];
        number_compact(value.as.number, buffer);
        sb_puts(&sb, buffer);
    } else {
        value_stringify(&sb, value);
    }
    sb_putc(&sb, '\n');
    fwrite(sb.data, 1, sb.length, stdout);
    return 0;
}

static int run(const char *source, size_t length) {
    TokenArray tokens = scan_tokens(source, length);
    StmtList program = parse_program(&tokens);
    if (had_error) {
        return SYNTAX_ERROR;
    }
    resolve_program(&program);
    if (had_error) {
        return SYNTAX_ERROR;
    }
    interpreter_init();
    interpret_program(&program); /* exits with 70 on a runtime error */
    return 0;
}

static int run_command(const char *command, const char *source, size_t length) {
    if (strcmp(command, "tokenize") == 0) {
        return tokenize(source, length);
    }
    if (strcmp(command, "parse") == 0) {
        return parse(source, length);
    }
    if (strcmp(command, "evaluate") == 0) {
        return evaluate(source, length);
    }
    if (strcmp(command, "run") == 0) {
        return run(source, length);
    }
    fprintf(stderr, "Unknown command: %s\n", command);
    return 1;
}

/* The tree-walker nests native frames for every Lox call, block and subexpression, so a default 8 MB stack can
   run out before the interpreter's call-depth limit is reached. The work runs on a thread with a bigger stack. */
#define STACK_SIZE ((size_t)256 << 20)

typedef struct {
    const char *command;
    const char *source;
    size_t length;
    int code;
} Job;

static void *run_job(void *arg) {
    Job *job = arg;
    job->code = run_command(job->command, job->source, job->length);
    return NULL;
}

static int run_with_big_stack(Job *job) {
#ifndef _WIN32
    pthread_attr_t attributes;
    if (pthread_attr_init(&attributes) == 0) {
        pthread_t thread;
        bool started = pthread_attr_setstacksize(&attributes, STACK_SIZE) == 0 &&
                       pthread_create(&thread, &attributes, run_job, job) == 0;
        pthread_attr_destroy(&attributes);
        if (started) {
            pthread_join(thread, NULL);
            return job->code;
        }
    }
#endif
    run_job(job); /* no thread to be had: use this one's stack */
    return job->code;
}

int main(int argc, char *argv[]) {
#ifdef _WIN32
    /* Write bytes as they are: UTF-8 passes through and "\n" stays "\n". */
    _setmode(1, _O_BINARY); /* stdout */
    _setmode(2, _O_BINARY); /* stderr */
#endif
    /* stdout is fully buffered; runtime_error() and exit() flush it. */
    setvbuf(stdout, NULL, _IOFBF, 1 << 16);

    if (argc < 3) {
        fprintf(stderr, "Usage: ./your_program.sh tokenize|parse|evaluate|run <filename>\n");
        return 1;
    }

    size_t length = 0;
    char *source = read_file(argv[2], &length);
    if (source == NULL) {
        fprintf(stderr, "Error reading file: %s\n", argv[2]);
        return 1;
    }

    Job job = {argv[1], source, length, 0};
    int code = run_with_big_stack(&job);
    fflush(stdout);
    return code;
}
