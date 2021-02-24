#pragma once

// Unpacks a packfile into loose objects. A pack is "PACK", a version, an object
// count, then the objects. Each one is either a whole object, or a delta: a
// recipe for building it from another object in the pack.
// See https://git-scm.com/docs/gitformat-pack

#include <cstdint>
#include <string>
#include <string_view>

#include "repository.hpp"

namespace git::packfile {

// Writes every object in the pack to the repository. Returns how many there were.
std::uint32_t unpack_into(std::string_view pack, const Repository& repository);

// Builds an object from its base and a delta's copy/insert instructions.
std::string apply_delta(std::string_view base, std::string_view delta);

}  // namespace git::packfile
