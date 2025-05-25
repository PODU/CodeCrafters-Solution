#include "bencode.hpp"

#include <charconv>
#include <stdexcept>

const std::string& Value::as_string() const {
    if (auto* text = std::get_if<std::string>(&data)) return *text;
    throw std::invalid_argument("expected a bencoded string");
}

int64_t Value::as_integer() const {
    if (auto* number = std::get_if<int64_t>(&data)) return *number;
    throw std::invalid_argument("expected a bencoded integer");
}

const List& Value::as_list() const {
    if (auto* list = std::get_if<List>(&data)) return *list;
    throw std::invalid_argument("expected a bencoded list");
}

const Dict& Value::as_dict() const {
    if (auto* dict = std::get_if<Dict>(&data)) return *dict;
    throw std::invalid_argument("expected a bencoded dictionary");
}

const Value* Value::find(const std::string& key) const {
    const Dict& dict = as_dict();
    auto it = dict.find(key);
    return it == dict.end() ? nullptr : &it->second;
}

namespace {

class Decoder {
public:
    explicit Decoder(const std::string& data) : data_(data) {}

    std::size_t position() const { return position_; }

    Value next() {
        char type = peek();
        if (type == 'i') {
            position_++;
            return Value(parse_integer(read_until('e')));
        }
        if (type == 'l') {
            position_++;
            List list;
            while (peek() != 'e') {
                list.push_back(next());
            }
            position_++;
            return Value(std::move(list));
        }
        if (type == 'd') {
            position_++;
            Dict dict;
            while (peek() != 'e') {
                std::string key = next().as_string();
                dict.insert_or_assign(std::move(key), next());
            }
            position_++;
            return Value(std::move(dict));
        }
        if (type >= '0' && type <= '9') {
            int64_t length = parse_integer(read_until(':'));
            if (length < 0 || static_cast<uint64_t>(length) > data_.size() - position_) {
                throw std::invalid_argument("string runs past the end of the data");
            }
            std::string text = data_.substr(position_, static_cast<std::size_t>(length));
            position_ += static_cast<std::size_t>(length);
            return Value(std::move(text));
        }
        throw std::invalid_argument("unexpected byte '" + std::string(1, type) + "' at position " +
                                    std::to_string(position_));
    }

private:
    char peek() const {
        if (position_ >= data_.size()) {
            throw std::invalid_argument("unexpected end of bencoded data");
        }
        return data_[position_];
    }

    std::string read_until(char terminator) {
        std::size_t start = position_;
        while (peek() != terminator) {
            position_++;
        }
        return data_.substr(start, position_++ - start);
    }

    static int64_t parse_integer(const std::string& text) {
        int64_t value = 0;
        auto [end, error] = std::from_chars(text.data(), text.data() + text.size(), value);
        if (error != std::errc() || end != text.data() + text.size() || text.empty()) {
            throw std::invalid_argument("bad bencoded number \"" + text + "\"");
        }
        return value;
    }

    const std::string& data_;
    std::size_t position_ = 0;
};

void write(const Value& value, std::string& out) {
    if (auto* text = std::get_if<std::string>(&value.data)) {
        out += std::to_string(text->size());
        out += ':';
        out += *text;
    } else if (auto* number = std::get_if<int64_t>(&value.data)) {
        out += 'i';
        out += std::to_string(*number);
        out += 'e';
    } else if (auto* list = std::get_if<List>(&value.data)) {
        out += 'l';
        for (const Value& item : *list) write(item, out);
        out += 'e';
    } else {
        out += 'd';
        // Bencode wants keys in byte order, which std::map already keeps them in.
        for (const auto& [key, item] : std::get<Dict>(value.data)) {
            out += std::to_string(key.size());
            out += ':';
            out += key;
            write(item, out);
        }
        out += 'e';
    }
}

}  // namespace

namespace bencode {

Value decode(const std::string& data) {
    Decoder decoder(data);
    Value value = decoder.next();
    if (decoder.position() != data.size()) {
        throw std::invalid_argument("trailing data after bencoded value at byte " +
                                    std::to_string(decoder.position()));
    }
    return value;
}

Value decode_prefix(const std::string& data, std::size_t& end) {
    Decoder decoder(data);
    Value value = decoder.next();
    end = decoder.position();
    return value;
}

std::string encode(const Value& value) {
    std::string out;
    write(value, out);
    return out;
}

}  // namespace bencode
