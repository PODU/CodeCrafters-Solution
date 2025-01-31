#include "interpreter.h"

#include <time.h>

#include "environment.h"
#include "object.h"
#include "reporter.h"

/* Walks the syntax tree and runs it. */

typedef enum { EXEC_NORMAL, EXEC_RETURN } ExecResult;

/* Deeper than this, a call is a "Stack overflow." runtime error rather than a native stack overflow. */
#define MAX_CALL_DEPTH 10000

static Environment *globals;
static int call_depth; /* Lox calls in progress */
static Environment *environment;
static Value return_value; /* set when a statement finishes with EXEC_RETURN */

static const char *name_this;
static const char *name_super;
static const char *name_init;

static Value evaluate(Expr *expr);
static ExecResult execute(Stmt *stmt);

static Value clock_native(int argc, Value *args) {
    (void)argc;
    (void)args;
    return number_value((double)time(NULL));
}

void interpreter_init(void) {
    globals = new_environment(NULL);
    environment = globals;
    name_this = intern_cstr("this");
    name_super = intern_cstr("super");
    name_init = intern_cstr("init");
    env_define(globals, intern_cstr("clock"), obj_value((Obj *)new_native(0, clock_native)));
}

static ExecResult execute_block(StmtList *statements, Environment *scope) {
    Environment *previous = environment;
    environment = scope;
    ExecResult result = EXEC_NORMAL;
    for (int i = 0; i < statements->count; i++) {
        result = execute(statements->items[i]);
        if (result == EXEC_RETURN) {
            break;
        }
    }
    environment = previous;
    return result;
}

static void define_class(Stmt *stmt) {
    ObjClass *superclass = NULL;
    Expr *superclass_expr = stmt->as.class_stmt.superclass;
    if (superclass_expr != NULL) {
        Value value = evaluate(superclass_expr);
        if (!is_obj_type(value, OBJ_CLASS)) {
            runtime_error(superclass_expr->as.variable.name, "Superclass must be a class.");
        }
        superclass = AS_CLASS(value);
    }

    const char *name = stmt->as.class_stmt.name->lexeme;
    env_define(environment, name, nil_value());
    if (superclass != NULL) {
        /* Matches the extra scope the resolver made, so "super" sits where it expects. */
        environment = new_environment(environment);
        env_define(environment, name_super, obj_value((Obj *)superclass));
    }

    ObjClass *klass = new_class(name, superclass);
    for (int i = 0; i < stmt->as.class_stmt.methods.count; i++) {
        Stmt *method = stmt->as.class_stmt.methods.items[i];
        const char *method_name = method->as.function.name->lexeme;
        ObjFunction *function = new_function(method, environment, method_name == name_init);
        table_set(&klass->methods, method_name, obj_value((Obj *)function));
    }

    if (superclass != NULL) {
        environment = environment->enclosing;
    }
    env_assign(environment, stmt->as.class_stmt.name, obj_value((Obj *)klass));
}

static void print_value(Value value) {
    static StrBuf sb;
    sb.length = 0;
    value_stringify(&sb, value);
    sb_putc(&sb, '\n');
    fwrite(sb.data, 1, sb.length, stdout);
}

static ExecResult execute(Stmt *stmt) {
    switch (stmt->kind) {
        case STMT_EXPRESSION:
            evaluate(stmt->as.expression.expression);
            return EXEC_NORMAL;
        case STMT_PRINT:
            print_value(evaluate(stmt->as.print.expression));
            return EXEC_NORMAL;
        case STMT_VAR: {
            Value value = nil_value();
            if (stmt->as.var.initializer != NULL) {
                value = evaluate(stmt->as.var.initializer);
            }
            env_define(environment, stmt->as.var.name->lexeme, value);
            return EXEC_NORMAL;
        }
        case STMT_BLOCK:
            return execute_block(&stmt->as.block.statements, new_environment(environment));
        case STMT_IF:
            if (is_truthy(evaluate(stmt->as.if_stmt.condition))) {
                return execute(stmt->as.if_stmt.then_branch);
            }
            if (stmt->as.if_stmt.else_branch != NULL) {
                return execute(stmt->as.if_stmt.else_branch);
            }
            return EXEC_NORMAL;
        case STMT_WHILE:
            while (is_truthy(evaluate(stmt->as.while_stmt.condition))) {
                if (execute(stmt->as.while_stmt.body) == EXEC_RETURN) {
                    return EXEC_RETURN;
                }
            }
            return EXEC_NORMAL;
        case STMT_FUNCTION: {
            ObjFunction *function = new_function(stmt, environment, false);
            env_define(environment, stmt->as.function.name->lexeme, obj_value((Obj *)function));
            return EXEC_NORMAL;
        }
        case STMT_RETURN:
            return_value = stmt->as.return_stmt.value == NULL ? nil_value() : evaluate(stmt->as.return_stmt.value);
            return EXEC_RETURN;
        case STMT_CLASS:
            define_class(stmt);
            return EXEC_NORMAL;
    }
    return EXEC_NORMAL;
}

static Value call_function(ObjFunction *function, int argc, Value *args) {
    Environment *scope = new_environment(function->closure);
    TokenList *params = &function->declaration->as.function.params;
    for (int i = 0; i < argc; i++) {
        env_define(scope, params->items[i]->lexeme, args[i]);
    }
    ExecResult result = execute_block(&function->declaration->as.function.body, scope);
    /* init always hands back the instance, even after a bare "return;". */
    if (function->is_initializer) {
        return env_get_at(function->closure, 0, name_this);
    }
    return result == EXEC_RETURN ? return_value : nil_value();
}

static int arity_of(Value callee) {
    switch (callee.as.obj->type) {
        case OBJ_FUNCTION:
            return function_arity(AS_FUNCTION(callee));
        case OBJ_NATIVE:
            return AS_NATIVE(callee)->arity;
        case OBJ_CLASS: {
            ObjFunction *initializer = class_find_method(AS_CLASS(callee), name_init);
            return initializer == NULL ? 0 : function_arity(initializer);
        }
        default:
            return 0;
    }
}

static Value call_value(Value callee, int argc, Value *args) {
    switch (callee.as.obj->type) {
        case OBJ_FUNCTION:
            return call_function(AS_FUNCTION(callee), argc, args);
        case OBJ_NATIVE:
            return AS_NATIVE(callee)->function(argc, args);
        case OBJ_CLASS: {
            ObjClass *klass = AS_CLASS(callee);
            ObjInstance *instance = new_instance(klass);
            ObjFunction *initializer = class_find_method(klass, name_init);
            if (initializer != NULL) {
                call_function(function_bind(initializer, instance), argc, args);
            }
            return obj_value((Obj *)instance);
        }
        default:
            return nil_value();
    }
}

static Value call(Expr *expr) {
    Value callee = evaluate(expr->as.call.callee);
    int argc = expr->as.call.arguments.count;
    Value small[8];
    Value *args = argc <= 8 ? small : xmalloc(sizeof(Value) * (size_t)argc);
    for (int i = 0; i < argc; i++) {
        args[i] = evaluate(expr->as.call.arguments.items[i]);
    }

    bool callable = callee.type == VAL_OBJ &&
                    (callee.as.obj->type == OBJ_FUNCTION || callee.as.obj->type == OBJ_NATIVE ||
                     callee.as.obj->type == OBJ_CLASS);
    if (!callable) {
        runtime_error(expr->as.call.paren, "Can only call functions and classes.");
    }
    int arity = arity_of(callee);
    if (argc != arity) {
        runtime_error(expr->as.call.paren, "Expected %d arguments but got %d.", arity, argc);
    }
    if (call_depth >= MAX_CALL_DEPTH) {
        runtime_error(expr->as.call.paren, "Stack overflow.");
    }
    call_depth++;
    Value result = call_value(callee, argc, args);
    call_depth--;
    if (args != small) {
        free(args);
    }
    return result;
}

static double number_operand(Token *op, Value operand, const char *message) {
    if (operand.type != VAL_NUMBER) {
        runtime_error(op, "%s", message);
    }
    return operand.as.number;
}

static Value binary(Expr *expr) {
    Value left = evaluate(expr->as.binary.left);
    Value right = evaluate(expr->as.binary.right);
    Token *op = expr->as.binary.op;

    switch (op->type) {
        case TOKEN_PLUS:
            if (left.type == VAL_NUMBER && right.type == VAL_NUMBER) {
                return number_value(left.as.number + right.as.number);
            }
            if (is_obj_type(left, OBJ_STRING) && is_obj_type(right, OBJ_STRING)) {
                return obj_value((Obj *)concat_strings(AS_STRING(left), AS_STRING(right)));
            }
            runtime_error(op, "Operands must be two numbers or two strings.");
            return nil_value();
        case TOKEN_EQUAL_EQUAL:
            return bool_value(values_equal(left, right));
        case TOKEN_BANG_EQUAL:
            return bool_value(!values_equal(left, right));
        default:
            break; /* everything else needs two numbers */
    }

    double a = number_operand(op, left, "Operands must be numbers.");
    double b = number_operand(op, right, "Operands must be numbers.");
    switch (op->type) {
        case TOKEN_MINUS: return number_value(a - b);
        case TOKEN_STAR: return number_value(a * b);
        case TOKEN_SLASH: return number_value(a / b); /* dividing by zero gives infinity */
        case TOKEN_GREATER: return bool_value(a > b);
        case TOKEN_GREATER_EQUAL: return bool_value(a >= b);
        case TOKEN_LESS: return bool_value(a < b);
        case TOKEN_LESS_EQUAL: return bool_value(a <= b);
        default: return nil_value();
    }
}

static Value look_up(Token *name, Expr *expr) {
    if (expr->depth >= 0) {
        return env_get_at(environment, expr->depth, name->lexeme);
    }
    return env_get(globals, name);
}

static Value super_method(Expr *expr) {
    int depth = expr->depth;
    ObjClass *superclass = AS_CLASS(env_get_at(environment, depth, name_super));
    /* "this" always lives one scope inside the scope that holds "super". */
    ObjInstance *instance = AS_INSTANCE(env_get_at(environment, depth - 1, name_this));
    Token *method_name = expr->as.super_expr.method;
    ObjFunction *method = class_find_method(superclass, method_name->lexeme);
    if (method == NULL) {
        runtime_error(method_name, "Undefined property '%s'.", method_name->lexeme);
    }
    return obj_value((Obj *)function_bind(method, instance));
}

static Value instance_get(ObjInstance *instance, Token *name) {
    Value value;
    /* Fields win over methods, so a field can shadow a method of the same name. */
    if (table_get(&instance->fields, name->lexeme, &value)) {
        return value;
    }
    ObjFunction *method = class_find_method(instance->klass, name->lexeme);
    if (method != NULL) {
        return obj_value((Obj *)function_bind(method, instance));
    }
    runtime_error(name, "Undefined property '%s'.", name->lexeme);
    return nil_value();
}

static Value evaluate(Expr *expr) {
    switch (expr->kind) {
        case EXPR_LITERAL:
            return expr->as.literal.value;
        case EXPR_GROUPING:
            return evaluate(expr->as.grouping.expression);
        case EXPR_UNARY: {
            Value right = evaluate(expr->as.unary.right);
            if (expr->as.unary.op->type == TOKEN_BANG) {
                return bool_value(!is_truthy(right));
            }
            return number_value(-number_operand(expr->as.unary.op, right, "Operand must be a number."));
        }
        case EXPR_BINARY:
            return binary(expr);
        case EXPR_LOGICAL: {
            /* Short-circuits, and hands back the operand itself rather than true or false. */
            Value left = evaluate(expr->as.binary.left);
            bool is_or = expr->as.binary.op->type == TOKEN_OR;
            if (is_or == is_truthy(left)) {
                return left;
            }
            return evaluate(expr->as.binary.right);
        }
        case EXPR_VARIABLE:
            return look_up(expr->as.variable.name, expr);
        case EXPR_ASSIGN: {
            Value value = evaluate(expr->as.assign.value);
            if (expr->depth >= 0) {
                env_assign_at(environment, expr->depth, expr->as.assign.name->lexeme, value);
            } else {
                env_assign(globals, expr->as.assign.name, value);
            }
            return value;
        }
        case EXPR_CALL:
            return call(expr);
        case EXPR_GET: {
            Value object = evaluate(expr->as.get.object);
            if (!is_obj_type(object, OBJ_INSTANCE)) {
                runtime_error(expr->as.get.name, "Only instances have properties.");
            }
            return instance_get(AS_INSTANCE(object), expr->as.get.name);
        }
        case EXPR_SET: {
            Value object = evaluate(expr->as.set.object);
            if (!is_obj_type(object, OBJ_INSTANCE)) {
                runtime_error(expr->as.set.name, "Only instances have fields.");
            }
            Value value = evaluate(expr->as.set.value);
            table_set(&AS_INSTANCE(object)->fields, expr->as.set.name->lexeme, value);
            return value;
        }
        case EXPR_THIS:
            return look_up(expr->as.this_expr.keyword, expr);
        case EXPR_SUPER:
            return super_method(expr);
    }
    return nil_value();
}

Value interpret_expression(Expr *expr) {
    return evaluate(expr);
}

void interpret_program(StmtList *program) {
    for (int i = 0; i < program->count; i++) {
        execute(program->items[i]);
    }
}
