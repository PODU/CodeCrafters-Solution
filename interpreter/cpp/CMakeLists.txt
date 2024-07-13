cmake_minimum_required(VERSION 3.13)

project(codecrafters-interpreter)

if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release)
endif()

set(CMAKE_CXX_STANDARD 23) # Enable the C++23 standard

file(GLOB_RECURSE SOURCE_FILES src/*.cpp src/*.hpp)

add_executable(interpreter ${SOURCE_FILES})

# The interpreter runs on a thread with a big stack (see main).
find_package(Threads REQUIRED)
target_link_libraries(interpreter PRIVATE Threads::Threads)