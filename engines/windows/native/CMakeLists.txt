cmake_minimum_required(VERSION 3.16)
project(recording_engine_probe LANGUAGES CXX)
if(NOT WIN32 OR NOT CMAKE_SIZEOF_VOID_P EQUAL 8)
  message(FATAL_ERROR "The pinned OBS capability probe requires Windows x64")
endif()
add_executable(recording_engine_probe WIN32 probe.cpp)
target_compile_features(recording_engine_probe PRIVATE cxx_std_17)
target_compile_definitions(recording_engine_probe PRIVATE UNICODE _UNICODE WIN32_LEAN_AND_MEAN NOMINMAX _WIN32_WINNT=0x0A00 WINVER=0x0A00)
target_link_libraries(recording_engine_probe PRIVATE shell32 ole32)
# Embedded Flutter builds pass an explicit destination so their cached
# target-directory expression is evaluated here. Standalone installs retain
# their normal relative destination and caller-supplied install prefix.
set(PROBE_RUNTIME_INSTALL_DIR "tools")
if(DEFINED STUDIO_WINDOWS_BUNDLE_INSTALL_DIR)
  set(PROBE_RUNTIME_INSTALL_DIR "${STUDIO_WINDOWS_BUNDLE_INSTALL_DIR}/tools")
endif()
install(TARGETS recording_engine_probe RUNTIME DESTINATION "${PROBE_RUNTIME_INSTALL_DIR}" COMPONENT Runtime)
