#pragma once

#include <cstdint>
#include <span>
#include <stdexcept>
#include <string>
#include <vector>

/** The bytes aren't a whole DNS message: something runs past the end, or pointers loop. */
class MalformedMessage : public std::runtime_error {
public:
    using std::runtime_error::runtime_error;
};

/**
 * A DNS message: a 12-byte header, then the question, answer, authority and
 * additional sections. The wire format is in RFC 1035, section 4.1.
 */
struct Message {
    static constexpr std::uint16_t type_a = 1;
    static constexpr std::uint16_t class_in = 1;

    /** Only the flags. The section counts come from the vectors when the message is written. */
    struct Header {
        std::uint16_t id = 0;
        bool response = false;
        std::uint8_t opcode = 0;
        bool authoritative = false;
        bool truncated = false;
        bool recursion_desired = false;
        bool recursion_available = false;
        std::uint8_t response_code = 0;
    };

    struct Question {
        std::string name;
        std::uint16_t type = 0;
        std::uint16_t question_class = 0;
    };

    /** A resource record. data is kept as raw bytes: for an A record, the four bytes of the address. */
    struct ResourceRecord {
        std::string name;
        std::uint16_t type = 0;
        std::uint16_t record_class = 0;
        std::uint32_t ttl = 0;
        std::vector<std::uint8_t> data;
    };

    Header header;
    std::vector<Question> questions;
    std::vector<ResourceRecord> answers;
    std::vector<ResourceRecord> authorities;
    std::vector<ResourceRecord> additionals;

    /** Throws MalformedMessage if the packet can't be read as a DNS message. */
    static Message parse(std::span<const std::uint8_t> packet);

    /**
     * Writes the message out without compressing names. The tester doesn't need it,
     * and the answers stay small. Throws std::invalid_argument for a name with an
     * empty or over-long label.
     */
    std::vector<std::uint8_t> to_bytes() const;
};
