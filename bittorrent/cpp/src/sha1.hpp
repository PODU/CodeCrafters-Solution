#pragma once

#include <string>

// SHA-1 (FIPS 180-4), written out by hand so there's no crypto library to pull in.
// Returns the 20-byte digest as raw bytes.
std::string sha1(const std::string& data);
