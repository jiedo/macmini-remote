cmake_minimum_required(VERSION 3.5.0)
project(h264decoder)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

add_library(h264decoder SHARED h264_decoder.cpp)

target_link_libraries(h264decoder PUBLIC
    libace_napi.z.so
    libhilog_ndk.z.so
    libnative_window.so
    libnative_media_core.so
    libnative_media_codecbase.so
    libnative_media_vdec.so
)
