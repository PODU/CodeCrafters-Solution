#include "message.hpp"

#include <cstddef>
#include <string_view>
#include <utility>

namespace {

/** Reads a message front to back. Every read is bounds-checked against the packet. */
class Reader {
public:
    explicit Reader(std::span<const std::uint8_t> packet) : packet_(packet) {}

    std::uint8_t u8() {
        if (position_ >= packet_.size()) {
            throw MalformedMessage("message ends early");
        }
        return packet_[position_++];
    }

    std::uint16_t u16() {
        // Separate statements, because the operands of | could be evaluated in either order.
        std::uint16_t high = u8();
        return static_cast<std::uint16_t>(high << 8 | u8());
    }

    std::uint32_t u32() {
        std::uint32_t high = u16();
        return high << 16 | u16();
    }

    std::vector<Message::ResourceRecord> records(std::uint16_t count) {
        std::vector<Message::ResourceRecord> records;
        for (int i = 0; i < count; ++i) {
            Message::ResourceRecord record;
            record.name = name();
            record.type = u16();
            record.record_class = u16();
            record.ttl = u32();
            std::size_t data_length = u16();
            if (position_ + data_length > packet_.size()) {
                throw MalformedMessage("record data runs past the end of the message");
            }
            auto data = packet_.subspan(position_, data_length);
            record.data.assign(data.begin(), data.end());
            position_ += data_length;
            records.push_back(std::move(record));
        }
        return records;
    }

    /**
     * A name is a run of labels, each a length byte and that many characters,
     * ending with a zero length. To save space, a name can instead end with a
     * pointer: two bytes starting with binary 11, whose other 14 bits give
     * the offset of the rest of the name earlier in the message.
     */
    std::string name() {
        std::string name;
        std::size_t cursor = position_;
        bool jumped = false;
        int jumps = 0;
        while (true) {
            if (cursor >= packet_.size()) {
                throw MalformedMessage("name runs past the end of the message");
            }
            std::uint8_t label_length = packet_[cursor];
            if ((label_length & 0xC0) == 0xC0) {
                if (cursor + 1 >= packet_.size()) {
                    throw MalformedMessage("name runs past the end of the message");
                }
                if (++jumps > 64) {
                    throw MalformedMessage("compression pointers go round in a loop");
                }
                std::size_t target = static_cast<std::size_t>(label_length & 0x3F) << 8 | packet_[cursor + 1];
                if (!jumped) {
                    position_ = cursor + 2; // reading carries on after the pointer, not after where it points
                    jumped = true;
                }
                cursor = target;
                continue;
            }
            if (label_length == 0) {
                if (!jumped) {
                    position_ = cursor + 1;
                }
                return name;
            }
            if (cursor + 1 + label_length > packet_.size()) {
                throw MalformedMessage("label runs past the end of the message");
            }
            if (!name.empty()) {
                name += '.';
            }
            name.append(reinterpret_cast<const char*>(packet_.data() + cursor + 1), label_length);
            cursor += 1 + label_length;
        }
    }

private:
    std::span<const std::uint8_t> packet_;
    std::size_t position_ = 0;
};

void put_u16(std::vector<std::uint8_t>& out, unsigned value) {
    out.push_back(static_cast<std::uint8_t>(value >> 8));
    out.push_back(static_cast<std::uint8_t>(value));
}

/**
 * Writes a name as labels. Empty labels at the end are dropped, so "example.com."
 * is written like "example.com"; an empty label anywhere else is an error.
 */
void put_name(std::vector<std::uint8_t>& out, std::string_view name) {
    std::vector<std::string_view> labels;
    if (!name.empty()) {
        std::string_view rest = name;
        while (true) {
            auto dot = rest.find('.');
            labels.push_back(rest.substr(0, dot));
            if (dot == std::string_view::npos) {
                break;
            }
            rest.remove_prefix(dot + 1);
        }
        while (!labels.empty() && labels.back().empty()) {
            labels.pop_back();
        }
    }
    for (std::string_view label : labels) {
        if (label.empty() || label.size() > 63) {
            throw std::invalid_argument("bad label in " + std::string(name));
        }
        out.push_back(static_cast<std::uint8_t>(label.size()));
        out.insert(out.end(), label.begin(), label.end());
    }
    out.push_back(0); // the root: an empty label ends every name
}

} // namespace

Message Message::parse(std::span<const std::uint8_t> packet) {
    Reader in(packet);
    Message message;
    message.header.id = in.u16();
    std::uint16_t flags = in.u16();
    message.header.response = (flags & 0x8000) != 0;
    message.header.opcode = static_cast<std::uint8_t>(flags >> 11 & 0xF);
    message.header.authoritative = (flags & 0x0400) != 0;
    message.header.truncated = (flags & 0x0200) != 0;
    message.header.recursion_desired = (flags & 0x0100) != 0;
    message.header.recursion_available = (flags & 0x0080) != 0;
    message.header.response_code = static_cast<std::uint8_t>(flags & 0xF);
    std::uint16_t question_count = in.u16();
    std::uint16_t answer_count = in.u16();
    std::uint16_t authority_count = in.u16();
    std::uint16_t additional_count = in.u16();

    for (int i = 0; i < question_count; ++i) {
        Question question;
        question.name = in.name();
        question.type = in.u16();
        question.question_class = in.u16();
        message.questions.push_back(std::move(question));
    }
    message.answers = in.records(answer_count);
    message.authorities = in.records(authority_count);
    message.additionals = in.records(additional_count);
    return message;
}

std::vector<std::uint8_t> Message::to_bytes() const {
    std::vector<std::uint8_t> out;
    out.reserve(512);
    put_u16(out, header.id);
    unsigned flags = (header.response ? 0x8000u : 0u)
            | (header.opcode & 0xFu) << 11
            | (header.authoritative ? 0x0400u : 0u)
            | (header.truncated ? 0x0200u : 0u)
            | (header.recursion_desired ? 0x0100u : 0u)
            | (header.recursion_available ? 0x0080u : 0u)
            | (header.response_code & 0xFu);
    put_u16(out, flags);
    put_u16(out, static_cast<unsigned>(questions.size()));
    put_u16(out, static_cast<unsigned>(answers.size()));
    put_u16(out, static_cast<unsigned>(authorities.size()));
    put_u16(out, static_cast<unsigned>(additionals.size()));

    for (const Question& question : questions) {
        put_name(out, question.name);
        put_u16(out, question.type);
        put_u16(out, question.question_class);
    }
    for (const auto* section : {&answers, &authorities, &additionals}) {
        for (const ResourceRecord& record : *section) {
            put_name(out, record.name);
            put_u16(out, record.type);
            put_u16(out, record.record_class);
            put_u16(out, record.ttl >> 16);
            put_u16(out, record.ttl);
            put_u16(out, static_cast<unsigned>(record.data.size()));
            out.insert(out.end(), record.data.begin(), record.data.end());
        }
    }
    return out;
}
