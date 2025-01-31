#ifndef LOX_OBJECT_H
#define LOX_OBJECT_H

#include "ast.h"
#include "environment.h"
#include "table.h"

typedef enum {
    OBJ_STRING,
    OBJ_FUNCTION,
    OBJ_NATIVE,
    OBJ_CLASS,
    OBJ_INSTANCE
} ObjType;

struct Obj {
    ObjType type;
};

typedef struct {
    Obj obj;
    size_t length;
    char *chars; /* NUL-terminated */
} ObjString;

typedef struct {
    Obj obj;
    Stmt *declaration; /* a STMT_FUNCTION */
    Environment *closure;
    bool is_initializer;
} ObjFunction;

typedef Value (*NativeFn)(int argc, Value *args);

typedef struct {
    Obj obj;
    int arity;
    NativeFn function;
} ObjNative;

typedef struct ObjClass ObjClass;

struct ObjClass {
    Obj obj;
    const char *name;
    ObjClass *superclass; /* may be NULL */
    Table methods;        /* name -> ObjFunction */
};

typedef struct {
    Obj obj;
    ObjClass *klass;
    Table fields;
} ObjInstance;

static inline bool is_obj_type(Value value, ObjType type) {
    return value.type == VAL_OBJ && value.as.obj->type == type;
}

#define AS_STRING(value) ((ObjString *)(value).as.obj)
#define AS_FUNCTION(value) ((ObjFunction *)(value).as.obj)
#define AS_NATIVE(value) ((ObjNative *)(value).as.obj)
#define AS_CLASS(value) ((ObjClass *)(value).as.obj)
#define AS_INSTANCE(value) ((ObjInstance *)(value).as.obj)

ObjString *new_string(const char *chars, size_t length); /* copies chars */
ObjString *concat_strings(const ObjString *a, const ObjString *b);
ObjFunction *new_function(Stmt *declaration, Environment *closure, bool is_initializer);
ObjNative *new_native(int arity, NativeFn function);
ObjClass *new_class(const char *name, ObjClass *superclass);
ObjInstance *new_instance(ObjClass *klass);

/* Looks in the class first, then up the chain of superclasses. NULL if not found. */
ObjFunction *class_find_method(ObjClass *klass, const char *name);

/* A copy of the method with "this" bound to the instance. */
ObjFunction *function_bind(ObjFunction *function, ObjInstance *instance);

int function_arity(const ObjFunction *function);

#endif
