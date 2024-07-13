#pragma once
#include <memory>
#include <string>

struct Callable;
struct LoxInstance;

// A Lox value: nil, a boolean, a number (double), a string, something callable, or a class instance.
class Value {
public:
    enum Kind { NIL, BOOL, NUMBER, STRING, CALLABLE, INSTANCE };

    Value() : kind_(NIL), bool_(false), number_(0) {}
    static Value boolean(bool b) { Value v; v.kind_ = BOOL; v.bool_ = b; return v; }
    static Value number(double n) { Value v; v.kind_ = NUMBER; v.number_ = n; return v; }
    static Value string(const std::string& s) {
        Value v; v.kind_ = STRING; v.string_ = std::make_shared<std::string>(s); return v;
    }
    static Value callable(const std::shared_ptr<Callable>& c) { Value v; v.kind_ = CALLABLE; v.callable_ = c; return v; }
    static Value instance(const std::shared_ptr<LoxInstance>& i) { Value v; v.kind_ = INSTANCE; v.instance_ = i; return v; }

    Kind kind() const { return kind_; }
    bool isNil() const { return kind_ == NIL; }
    bool isBool() const { return kind_ == BOOL; }
    bool isNumber() const { return kind_ == NUMBER; }
    bool isString() const { return kind_ == STRING; }
    bool isCallable() const { return kind_ == CALLABLE; }
    bool isInstance() const { return kind_ == INSTANCE; }

    bool asBool() const { return bool_; }
    double asNumber() const { return number_; }
    const std::string& asString() const { return *string_; }
    const std::shared_ptr<Callable>& asCallable() const { return callable_; }
    const std::shared_ptr<LoxInstance>& asInstance() const { return instance_; }

    // Only false and nil are falsey.
    bool isTruthy() const;
    bool equals(const Value& other) const;
    // How print shows the value.
    std::string toString() const;

private:
    Kind kind_;
    bool bool_;
    double number_;
    std::shared_ptr<std::string> string_;
    std::shared_ptr<Callable> callable_;
    std::shared_ptr<LoxInstance> instance_;
};
