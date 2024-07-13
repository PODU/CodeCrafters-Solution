#include "value.hpp"
#include "numbers.hpp"
#include "runtime.hpp"

bool Value::isTruthy() const {
    if (kind_ == NIL) return false;
    if (kind_ == BOOL) return bool_;
    return true;
}

bool Value::equals(const Value& other) const {
    if (kind_ != other.kind_) return false;
    switch (kind_) {
        case NIL: return true;
        case BOOL: return bool_ == other.bool_;
        case NUMBER: return number_ == other.number_; // IEEE: -0 == 0, NaN != NaN
        case STRING: return *string_ == *other.string_;
        case CALLABLE: return callable_.get() == other.callable_.get();
        case INSTANCE: return instance_.get() == other.instance_.get();
    }
    return false;
}

std::string Value::toString() const {
    switch (kind_) {
        case NIL: return "nil";
        case BOOL: return bool_ ? "true" : "false";
        case NUMBER: return numbers::plain(number_);
        case STRING: return *string_;
        case CALLABLE: return callable_->toString();
        case INSTANCE: return instance_->toString();
    }
    return "";
}
