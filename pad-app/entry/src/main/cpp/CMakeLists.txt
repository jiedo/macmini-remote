cmake_minimum_required(VERSION 3.7.0)
project(macminiremote_native)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})
set(PAD_APP_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR}/../../../..)
set(THIRD_PARTY_ROOT_PATH ${PAD_APP_ROOT_PATH}/third_party)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(DEFINED PACKAGE_FIND_FILE)
    include(${PACKAGE_FIND_FILE})
endif()

add_library(h264decoder SHARED h264_decoder.cpp)

target_link_libraries(h264decoder PUBLIC
    libace_napi.z.so
    libhilog_ndk.z.so
    libnative_window.so
    libnative_media_core.so
    libnative_media_codecbase.so
    libnative_media_vdec.so
)

set(ENABLE_PROGRAMS OFF CACHE BOOL "" FORCE)
set(ENABLE_TESTING OFF CACHE BOOL "" FORCE)
set(MBEDTLS_FATAL_WARNINGS OFF CACHE BOOL "" FORCE)
set(USE_STATIC_MBEDTLS_LIBRARY ON CACHE BOOL "" FORCE)
set(USE_SHARED_MBEDTLS_LIBRARY OFF CACHE BOOL "" FORCE)
set(DISABLE_PACKAGE_CONFIG_AND_INSTALL ON CACHE BOOL "" FORCE)
add_subdirectory(${THIRD_PARTY_ROOT_PATH}/mbedtls-3.6.3
                 ${CMAKE_CURRENT_BINARY_DIR}/mbedtls)

set(BUILD_STATIC_LIBS ON CACHE BOOL "" FORCE)
set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(BUILD_TESTING OFF CACHE BOOL "" FORCE)
set(LIBSSH2_DISABLE_INSTALL ON CACHE BOOL "" FORCE)
set(CRYPTO_BACKEND "mbedTLS" CACHE STRING "" FORCE)
set(MBEDTLS_FOUND TRUE CACHE BOOL "" FORCE)
set(MBEDTLS_INCLUDE_DIR ${THIRD_PARTY_ROOT_PATH}/mbedtls-3.6.3/include CACHE PATH "" FORCE)
set(MBEDTLS_INCLUDE_DIRS ${THIRD_PARTY_ROOT_PATH}/mbedtls-3.6.3/include CACHE STRING "" FORCE)
set(MBEDCRYPTO_LIBRARY mbedcrypto CACHE STRING "" FORCE)
set(MBEDTLS_LIBRARIES mbedcrypto CACHE STRING "" FORCE)
set(MBEDTLS_VERSION 3.6.3 CACHE STRING "" FORCE)
add_subdirectory(${THIRD_PARTY_ROOT_PATH}/libssh2-1.11.1
                 ${CMAKE_CURRENT_BINARY_DIR}/libssh2)

add_library(sshtunnel SHARED
    ssh_tunnel_napi.cpp
    ssh_tunnel.cpp
    ssh_identity.c
    ssh_key.cpp
    ed25519_ohos.cpp
)

# ssh_identity.c uses libssh2 internals, so it needs the private headers and the same configuration.
set_source_files_properties(ssh_identity.c PROPERTIES
    COMPILE_DEFINITIONS "HAVE_CONFIG_H;LIBSSH2_MBEDTLS"
    INCLUDE_DIRECTORIES "${THIRD_PARTY_ROOT_PATH}/libssh2-1.11.1/src;${CMAKE_CURRENT_BINARY_DIR}/libssh2/src"
)

target_include_directories(sshtunnel PRIVATE
    ${NATIVERENDER_ROOT_PATH}
)

target_link_libraries(sshtunnel PUBLIC
    libace_napi.z.so
    libohcrypto.so
    libssh2_static
    mbedcrypto
    pthread
)
