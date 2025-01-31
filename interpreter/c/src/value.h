#ifndef LOX_VALUE_H
#define LOX_VALUE_H

#include "common.h"

typedef struct Obj Obj;

typedef enum {
    VAL_NIL,
    VAL_BOOL,
    VAL_NUMBER,
    VAL_OBJ
} ValueType;

/* A Lox value: nil, a boolean, a double, or a pointer to a heap object. */
typedef struct {
    ValueType type;
    union {
        bool boolean;
        double number;
        Obj *obj;
    } as;
} Value;

Value nil_value(void);
Value bool_value(bool b);
Value number_value(double n);
Value obj_value(Obj *obj);

bool is_truthy(Value value);
bool values_equal(Value a, Value b);

/* Appends the value as print shows it. */
void value_stringify(StrBuf *sb, Value value);

#endif
