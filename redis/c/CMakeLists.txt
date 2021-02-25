cmake_minimum_required(VERSION 3.13)

project(codecrafters-redis)

file(GLOB_RECURSE SOURCE_FILES src/*.c src/*.h)

set(CMAKE_C_STANDARD 23) # Enable the C23 standard

find_package(Threads REQUIRED)

add_executable(redis ${SOURCE_FILES})
target_compile_definitions(redis PRIVATE _GNU_SOURCE)
target_link_libraries(redis PRIVATE Threads::Threads m)
