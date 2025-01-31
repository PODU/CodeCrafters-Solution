#include "object.h"

ObjString *new_string(const char *chars, size_t length) {
    ObjString *string = xmalloc(sizeof(ObjString));
    string->obj.type = OBJ_STRING;
    string->length = length;
    string->chars = xstrndup(chars, length);
    return string;
}

ObjString *concat_strings(const ObjString *a, const ObjString *b) {
    ObjString *string = xmalloc(sizeof(ObjString));
    string->obj.type = OBJ_STRING;
    string->length = a->length + b->length;
    string->chars = xmalloc(string->length + 1);
    memcpy(string->chars, a->chars, a->length);
    memcpy(string->chars + a->length, b->chars, b->length);
    string->chars[string->length] = '\0';
    return string;
}

ObjFunction *new_function(Stmt *declaration, Environment *closure, bool is_initializer) {
    ObjFunction *function = xmalloc(sizeof(ObjFunction));
    function->obj.type = OBJ_FUNCTION;
    function->declaration = declaration;
    function->closure = closure;
    function->is_initializer = is_initializer;
    return function;
}

ObjNative *new_native(int arity, NativeFn fn) {
    ObjNative *native = xmalloc(sizeof(ObjNative));
    native->obj.type = OBJ_NATIVE;
    native->arity = arity;
    native->function = fn;
    return native;
}

ObjClass *new_class(const char *name, ObjClass *superclass) {
    ObjClass *klass = xmalloc(sizeof(ObjClass));
    klass->obj.type = OBJ_CLASS;
    klass->name = name;
    klass->superclass = superclass;
    table_init(&klass->methods);
    return klass;
}

ObjInstance *new_instance(ObjClass *klass) {
    ObjInstance *instance = xmalloc(sizeof(ObjInstance));
    instance->obj.type = OBJ_INSTANCE;
    instance->klass = klass;
    table_init(&instance->fields);
    return instance;
}

ObjFunction *class_find_method(ObjClass *klass, const char *name) {
    for (ObjClass *k = klass; k != NULL; k = k->superclass) {
        Value method;
        if (table_get(&k->methods, name, &method)) {
            return AS_FUNCTION(method);
        }
    }
    return NULL;
}

ObjFunction *function_bind(ObjFunction *function, ObjInstance *instance) {
    Environment *env = new_environment(function->closure);
    env_define(env, intern_cstr("this"), obj_value((Obj *)instance));
    return new_function(function->declaration, env, function->is_initializer);
}

int function_arity(const ObjFunction *function) {
    return function->declaration->as.function.params.count;
}
