#pragma once
#include <map>
#include <memory>
#include <string>
#include <vector>
#include "ast.hpp"
#include "environment.hpp"

class Interpreter;
struct LoxInstance;

// Anything that can go before (...): functions, classes, and native functions like clock.
struct Callable {
    virtual ~Callable() {}
    virtual int arity() const = 0;
    virtual Value call(Interpreter& interpreter, const std::vector<Value>& arguments) = 0;
    virtual std::string toString() const = 0;
};

struct NativeClock : Callable {
    int arity() const { return 0; }
    Value call(Interpreter& interpreter, const std::vector<Value>& arguments);
    std::string toString() const { return "<native fn>"; }
};

struct LoxFunction : Callable {
    LoxFunction(const std::shared_ptr<FunctionStmt>& declaration, const std::shared_ptr<Environment>& closure,
                bool isInitializer)
        : declaration(declaration), closure(closure), isInitializer(isInitializer) {}

    // A copy of this method with "this" pointing at the given instance.
    std::shared_ptr<LoxFunction> bind(const std::shared_ptr<LoxInstance>& instance) const;
    int arity() const { return static_cast<int>(declaration->params.size()); }
    Value call(Interpreter& interpreter, const std::vector<Value>& arguments);
    std::string toString() const { return "<fn " + declaration->name.lexeme + ">"; }

    std::shared_ptr<FunctionStmt> declaration;
    std::shared_ptr<Environment> closure;
    bool isInitializer;
};

struct LoxClass : Callable, std::enable_shared_from_this<LoxClass> {
    LoxClass(const std::string& name, const std::shared_ptr<LoxClass>& superclass,
             const std::map<std::string, std::shared_ptr<LoxFunction> >& methods)
        : name(name), superclass(superclass), methods(methods) {}

    // Looks in this class first, then up the chain of superclasses.
    std::shared_ptr<LoxFunction> findMethod(const std::string& name) const;
    // Calling a class makes an instance and runs init, if there is one, with the arguments.
    Value call(Interpreter& interpreter, const std::vector<Value>& arguments);
    int arity() const;
    std::string toString() const { return name; }

    std::string name;
    std::shared_ptr<LoxClass> superclass;
    std::map<std::string, std::shared_ptr<LoxFunction> > methods;
};

struct LoxInstance : std::enable_shared_from_this<LoxInstance> {
    explicit LoxInstance(const std::shared_ptr<LoxClass>& loxClass) : loxClass(loxClass) {}

    // Fields win over methods, so a field can shadow a method of the same name.
    Value get(const Token& name);
    void set(const Token& name, const Value& value) { fields[name.lexeme] = value; }
    std::string toString() const { return loxClass->name + " instance"; }

    std::shared_ptr<LoxClass> loxClass;
    std::map<std::string, Value> fields;
};
