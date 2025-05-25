cmake_minimum_required(VERSION 3.13)

project(codecrafters-bittorrent)

set(CMAKE_CXX_STANDARD 23) # Enable the C++23 standard

file(GLOB_RECURSE SOURCE_FILES src/*.cpp src/*.hpp)

find_package(Threads REQUIRED)

add_executable(bittorrent ${SOURCE_FILES})

target_link_libraries(bittorrent PRIVATE Threads::Threads)

# Only for building locally on Windows. CodeCrafters builds on Linux.
if(WIN32)
  target_link_libraries(bittorrent PRIVATE ws2_32)
endif()
