cmake_minimum_required(VERSION 3.13)

project(codecrafters-dns-server)

set(CMAKE_CXX_STANDARD 23) # Enable the C++23 standard

file(GLOB_RECURSE SOURCE_FILES src/*.cpp src/*.hpp)

find_package(Threads REQUIRED)

add_executable(dns-server ${SOURCE_FILES})

target_link_libraries(dns-server PRIVATE Threads::Threads)
