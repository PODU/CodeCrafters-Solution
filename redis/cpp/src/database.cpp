#include "database.hpp"

#include <algorithm>
#include <chrono>
#include <utility>

#include "util.hpp"

std::string StreamId::toString() const {
    return std::to_string(millis) + "-" + std::to_string(sequence);
}

Value* Database::get(const std::string& key) {
    auto deadline = expiresAt_.find(key);
    if (deadline != expiresAt_.end() && deadline->second <= nowMillis()) {
        values_.erase(key);
        expiresAt_.erase(deadline);
    }
    auto it = values_.find(key);
    return it == values_.end() ? nullptr : &it->second;
}

Value& Database::put(const std::string& key, Value value) {
    auto [it, inserted] = values_.insert_or_assign(key, std::move(value));
    touch(key);
    return it->second;
}

void Database::expireAt(const std::string& key, std::optional<std::int64_t> deadline) {
    if (deadline) {
        expiresAt_[key] = *deadline;
    } else {
        expiresAt_.erase(key);
    }
}

bool Database::remove(const std::string& key) {
    bool existed = get(key) != nullptr;
    values_.erase(key);
    expiresAt_.erase(key);
    if (existed) {
        touch(key);
    }
    return existed;
}

void Database::touch(const std::string& key) {
    versions_[key]++;
    notifyAll();
}

std::int64_t Database::version(const std::string& key) const {
    auto it = versions_.find(key);
    return it == versions_.end() ? 0 : it->second;
}

std::vector<std::string> Database::keys() {
    std::vector<std::string> all;
    all.reserve(values_.size());
    for (const auto& entry : values_) {
        all.push_back(entry.first);
    }
    std::vector<std::string> live;
    for (const std::string& key : all) {
        if (get(key) != nullptr) {
            live.push_back(key);
        }
    }
    return live;
}

std::string Database::typeOf(const std::string& key) {
    Value* value = get(key);
    if (value == nullptr) {
        return "none";
    }
    if (std::holds_alternative<std::string>(*value)) {
        return "string";
    }
    if (std::holds_alternative<List>(*value)) {
        return "list";
    }
    if (std::holds_alternative<SortedSet>(*value)) {
        return "zset";
    }
    return "stream";
}

void Database::notifyAll() {
    changed_.notify_all();
}

void Database::waitFor(std::int64_t millis) {
    // Waiting releases `mutex` and takes it back before returning. Callers loop
    // and re-check, so capping one wait keeps huge timeouts from overflowing.
    millis = std::clamp<std::int64_t>(millis, 1, 3'600'000);
    changed_.wait_for(mutex, std::chrono::milliseconds(millis));
}

void Database::waitForever() {
    changed_.wait(mutex);
}
