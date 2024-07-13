#include "runtime.hpp"
#include <chrono>
#include "interpreter.hpp"
#include "reporter.hpp"

Value NativeClock::call(Interpreter&, const std::vector<Value>&) {
    using namespace std::chrono;
    long long millis = duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
    return Value::number(static_cast<double>(millis) / 1000.0);
}

std::shared_ptr<LoxFunction> LoxFunction::bind(const std::shared_ptr<LoxInstance>& instance) const {
    std::shared_ptr<Environment> environment = std::make_shared<Environment>(closure);
    environment->define("this", Value::instance(instance));
    return std::make_shared<LoxFunction>(declaration, environment, isInitializer);
}

Value LoxFunction::call(Interpreter& interpreter, const std::vector<Value>& arguments) {
    std::shared_ptr<Environment> environment = std::make_shared<Environment>(closure);
    for (std::size_t i = 0; i < arguments.size(); i++) {
        environment->define(declaration->params[i].lexeme, arguments[i]);
    }
    Interpreter::Completion completion = interpreter.executeBlock(declaration->body, environment);
    // A bare "return;" inside init still hands back the instance.
    if (isInitializer) return closure->getAt(0, "this");
    return completion == Interpreter::RETURNED ? interpreter.returnValue() : Value();
}

std::shared_ptr<LoxFunction> LoxClass::findMethod(const std::string& methodName) const {
    for (const LoxClass* klass = this; klass; klass = klass->superclass.get()) {
        std::map<std::string, std::shared_ptr<LoxFunction> >::const_iterator found = klass->methods.find(methodName);
        if (found != klass->methods.end()) return found->second;
    }
    return std::shared_ptr<LoxFunction>();
}

Value LoxClass::call(Interpreter& interpreter, const std::vector<Value>& arguments) {
    std::shared_ptr<LoxInstance> instance = std::make_shared<LoxInstance>(shared_from_this());
    std::shared_ptr<LoxFunction> initializer = findMethod("init");
    if (initializer) initializer->bind(instance)->call(interpreter, arguments);
    return Value::instance(instance);
}

int LoxClass::arity() const {
    std::shared_ptr<LoxFunction> initializer = findMethod("init");
    return initializer ? initializer->arity() : 0;
}

Value LoxInstance::get(const Token& name) {
    std::map<std::string, Value>::const_iterator found = fields.find(name.lexeme);
    if (found != fields.end()) return found->second;
    std::shared_ptr<LoxFunction> method = loxClass->findMethod(name.lexeme);
    if (method) return Value::callable(method->bind(shared_from_this()));
    throw RuntimeError(name, "Undefined property '" + name.lexeme + "'.");
}
