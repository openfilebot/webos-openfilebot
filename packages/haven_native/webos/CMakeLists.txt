cmake_minimum_required(VERSION 3.15)
project(haven_native_library LANGUAGES CXX)

# FLUTTER_TARGET_PLATFORM is "webos-<arch>"; libraries are kept per architecture.
string(REPLACE "webos-" "" HAVEN_ARCH "${FLUTTER_TARGET_PLATFORM}")
set(HAVEN_LIB_DIR "${CMAKE_CURRENT_SOURCE_DIR}/lib/${HAVEN_ARCH}")

if(NOT EXISTS "${HAVEN_LIB_DIR}/libhaven_native.so")
  message(FATAL_ERROR
    "Missing ${HAVEN_LIB_DIR}/libhaven_native.so. Run tool/build_native.sh ${HAVEN_ARCH} first.")
endif()

set(HAVEN_LIBRARIES "${HAVEN_LIB_DIR}/libhaven_native.so")

# Optional: without it, PDF pages cannot be shown. See README.md.
if(EXISTS "${HAVEN_LIB_DIR}/libpdfium.so")
  list(APPEND HAVEN_LIBRARIES "${HAVEN_LIB_DIR}/libpdfium.so")
else()
  message(STATUS "libpdfium.so not found for ${HAVEN_ARCH}; building without PDF pages.")
endif()

set(haven_native_bundled_libraries ${HAVEN_LIBRARIES} PARENT_SCOPE)
