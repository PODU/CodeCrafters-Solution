cmake_minimum_required(VERSION 3.13)

project(codecrafters-bittorrent)

file(GLOB_RECURSE SOURCE_FILES src/*.c src/*.h)

set(CMAKE_C_STANDARD 23) # Enable the C23 standard

set(THREADS_PREFER_PTHREAD_FLAG ON)
find_package(Threads REQUIRED)

add_executable(bittorrent ${SOURCE_FILES})
target_link_libraries(bittorrent PRIVATE Threads::Threads)
