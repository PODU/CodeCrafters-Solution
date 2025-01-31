#include "value.h"

#include "numbers.h"
#include "object.h"

Value nil_value(void) {
    Value value;
    value.type = VAL_NIL;
    value.as.number = 0;
    return value;
}

Value bool_value(bool b) {
    Value value;
    value.type = VAL_BOOL;
    value.as.boolean = b;
    return value;
}

Value number_value(double n) {
    Value value;
    value.type = VAL_NUMBER;
    value.as.number = n;
    return value;
}

Value obj_value(Obj *obj) {
    Value value;
    value.type = VAL_OBJ;
    value.as.obj = obj;
    return value;
}

bool is_truthy(Value value) {
    if (value.type == VAL_NIL) {
        return false;
    }
    if (value.type == VAL_BOOL) {
        return value.as.boolean;
    }
    return true;
}

bool values_equal(Value a, Value b) {
    if (a.type != b.type) {
        return false;
    }
    switch (a.type) {
        case VAL_NIL:
            return true;
        case VAL_BOOL:
            return a.as.boolean == b.as.boolean;
        case VAL_NUMBER:
            return a.as.number == b.as.number; /* IEEE: -0 == 0, NaN != NaN */
        case VAL_OBJ:
            if (is_obj_type(a, OBJ_STRING) && is_obj_type(b, OBJ_STRING)) {
                ObjString *x = AS_STRING(a);
                ObjString *y = AS_STRING(b);
                return x->length == y->length && memcmp(x->chars, y->chars, x->length) == 0;
            }
            return a.as.obj == b.as.obj;
    }
    return false;
}

void value_stringify(StrBuf *sb, Value value) {
    char buffer[NUMBER_BUFFER_SIZE];
    switch (value.type) {
        case VAL_NIL:
            sb_puts(sb, "nil");
            return;
        case VAL_BOOL:
            sb_puts(sb, value.as.boolean ? "true" : "false");
            return;
        case VAL_NUMBER:
            number_plain(value.as.number, buffer);
            sb_puts(sb, buffer);
            return;
        case VAL_OBJ:
            break;
    }
    switch (value.as.obj->type) {
        case OBJ_STRING:
            sb_append(sb, AS_STRING(value)->chars, AS_STRING(value)->length);
            break;
        case OBJ_FUNCTION:
            sb_puts(sb, "<fn ");
            sb_puts(sb, AS_FUNCTION(value)->declaration->as.function.name->lexeme);
            sb_puts(sb, ">");
            break;
        case OBJ_NATIVE:
            sb_puts(sb, "<native fn>");
            break;
        case OBJ_CLASS:
            sb_puts(sb, AS_CLASS(value)->name);
            break;
        case OBJ_INSTANCE:
            sb_puts(sb, AS_INSTANCE(value)->klass->name);
            sb_puts(sb, " instance");
            break;
    }
}
