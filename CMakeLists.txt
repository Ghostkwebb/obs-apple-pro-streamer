cmake_minimum_required(VERSION 3.24)

if(NOT APPLE)
    message(FATAL_ERROR "obs-apple-pro-streamer supports macOS only.")
endif()

set(CMAKE_OSX_ARCHITECTURES "arm64" CACHE STRING "Target macOS architecture")
set(CMAKE_OSX_DEPLOYMENT_TARGET "14.2" CACHE STRING "Minimum macOS version")

project(obs-apple-pro-streamer VERSION 1.0.0 LANGUAGES C CXX OBJCXX)

set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)

set(OBS_APP_PATH "/Applications/OBS.app" CACHE PATH "Path to OBS.app bundle")
set(OBS_STUDIO_VERSION "33.0.3" CACHE STRING "OBS Studio tag to sparse-checkout libobs headers from")
set(OBS_HEADERS_DIR "" CACHE PATH "Optional path to existing obs-studio/libobs headers directory")
set(SIMDE_INCLUDE_DIR "" CACHE PATH "Optional path to existing simde include root directory")
set(CODESIGN_IDENTITY "-" CACHE STRING "Code signing identity ('-' for ad-hoc)")

set(LIBOBS_FRAMEWORK "${OBS_APP_PATH}/Contents/Frameworks/libobs.framework")
if(NOT EXISTS "${LIBOBS_FRAMEWORK}")
    message(FATAL_ERROR "libobs.framework not found at ${LIBOBS_FRAMEWORK}. Set -DOBS_APP_PATH=/path/to/OBS.app")
endif()

# Locate or sparse-checkout libobs headers at OBS_STUDIO_VERSION.
if(OBS_HEADERS_DIR STREQUAL "")
    set(_obs_checkout_dir "${CMAKE_BINARY_DIR}/_deps/obs-studio")
    if(NOT EXISTS "${_obs_checkout_dir}/libobs/obs-module.h")
        find_package(Git REQUIRED)
        message(STATUS "Fetching OBS Studio ${OBS_STUDIO_VERSION} libobs headers...")
        execute_process(
            COMMAND "${GIT_EXECUTABLE}" clone --depth 1 --branch "${OBS_STUDIO_VERSION}" --filter=blob:none --sparse
                    https://github.com/obsproject/obs-studio.git "${_obs_checkout_dir}"
            RESULT_VARIABLE _git_rc
        )
        if(NOT _git_rc EQUAL 0)
            message(FATAL_ERROR "Failed to clone OBS Studio ${OBS_STUDIO_VERSION} headers.")
        endif()
        execute_process(
            COMMAND "${GIT_EXECUTABLE}" -C "${_obs_checkout_dir}" sparse-checkout set libobs
            RESULT_VARIABLE _git_rc
        )
        if(NOT _git_rc EQUAL 0)
            message(FATAL_ERROR "Failed to sparse-checkout libobs headers.")
        endif()
    endif()
    set(OBS_HEADERS_DIR "${_obs_checkout_dir}/libobs")
endif()

# Locate or shallow-clone SIMDe headers required by libobs/util/sse-intrin.h on arm64.
if(SIMDE_INCLUDE_DIR STREQUAL "")
    if(EXISTS "/opt/homebrew/include/simde/x86/sse2.h")
        set(SIMDE_INCLUDE_DIR "/opt/homebrew/include")
    elseif(EXISTS "/usr/local/include/simde/x86/sse2.h")
        set(SIMDE_INCLUDE_DIR "/usr/local/include")
    else()
        set(_simde_dir "${CMAKE_BINARY_DIR}/_deps/simde")
        if(NOT EXISTS "${_simde_dir}/simde/x86/sse2.h")
            find_package(Git REQUIRED)
            message(STATUS "Fetching SIMDe headers...")
            execute_process(
                COMMAND "${GIT_EXECUTABLE}" clone --depth 1 https://github.com/simd-everywhere/simde.git "${_simde_dir}"
                RESULT_VARIABLE _git_rc
            )
            if(NOT _git_rc EQUAL 0)
                message(FATAL_ERROR "Failed to clone SIMDe headers.")
            endif()
        endif()
        set(SIMDE_INCLUDE_DIR "${_simde_dir}")
    endif()
endif()

set(GENERATED_OBSCONFIG_DIR "${CMAKE_BINARY_DIR}/generated")
file(MAKE_DIRECTORY "${GENERATED_OBSCONFIG_DIR}")
file(WRITE "${GENERATED_OBSCONFIG_DIR}/obsconfig.h"
"#pragma once\n"
"#define OBS_VERSION \"${OBS_STUDIO_VERSION}\"\n"
"#define OBS_DATA_PATH \"\"\n"
"#define OBS_INSTALL_PREFIX \"\"\n"
"#define OBS_PLUGIN_DESTINATION \"\"\n"
"#define OBS_RELATIVE_PREFIX \"\"\n"
"#define OBS_RELEASE_CANDIDATE 0\n"
"#define OBS_BETA 0\n"
)

add_library(obs_libobs INTERFACE)
add_library(obs::libobs ALIAS obs_libobs)
target_include_directories(obs_libobs INTERFACE
    "${OBS_HEADERS_DIR}"
    "${GENERATED_OBSCONFIG_DIR}"
    "${SIMDE_INCLUDE_DIR}"
)
target_compile_options(obs_libobs INTERFACE
    "-F${OBS_APP_PATH}/Contents/Frameworks"
    "-fobjc-arc"
    "-Wall"
    "-Wextra"
)
target_link_options(obs_libobs INTERFACE
    "-F${OBS_APP_PATH}/Contents/Frameworks"
    "-framework" "libobs"
    "-Wl,-rpath,@executable_path/../Frameworks"
)

set(DIST_DIR "${CMAKE_BINARY_DIR}/dist")
file(MAKE_DIRECTORY "${DIST_DIR}")

if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
    set(CMAKE_INSTALL_PREFIX "$ENV{HOME}/Library/Application Support/obs-studio/plugins" CACHE PATH "Install directory for OBS plugins" FORCE)
endif()

add_subdirectory(plugins/obs-coreaudio-tap)
add_subdirectory(plugins/obs-vt-pro)
