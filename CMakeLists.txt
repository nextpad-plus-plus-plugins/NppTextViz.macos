cmake_minimum_required(VERSION 3.16)

set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0" CACHE STRING "Minimum macOS version")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64" CACHE STRING "Universal binary")

project(NppTextViz VERSION 1.0.0 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release)
endif()

# Host repo (headers only — NppPluginInterfaceMac.h + Scintilla.h)
set(NPP_HOST_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../notepad-plus-plus-macos"
    CACHE PATH "Path to the Nextpad++ host repo")

add_library(NppTextViz SHARED
    src/NppTextVizPlugin.mm
)

set_target_properties(NppTextViz PROPERTIES
    PREFIX ""
    SUFFIX ".dylib"
    OUTPUT_NAME "NppTextViz"
)

target_include_directories(NppTextViz PRIVATE
    "${NPP_HOST_DIR}/src"
    "${NPP_HOST_DIR}/scintilla/include"
)

target_compile_options(NppTextViz PRIVATE -fobjc-arc -Wall)

target_link_libraries(NppTextViz PRIVATE "-framework Cocoa")

# Bake the version into the dylib (otool -L shows current version 1.0.0)
target_link_options(NppTextViz PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")

# Install layout: plugins/NppTextViz/NppTextViz.dylib
install(TARGETS NppTextViz
    LIBRARY DESTINATION "NppTextViz"
)
