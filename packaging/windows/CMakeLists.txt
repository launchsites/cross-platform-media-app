cmake_minimum_required(VERSION 3.16)
project(media_workspace_launcher LANGUAGES CXX)
if(NOT WIN32)
  message(FATAL_ERROR "The desktop launcher requires Windows")
endif()
add_executable(media_workspace_launcher WIN32 launcher.cpp)
target_compile_features(media_workspace_launcher PRIVATE cxx_std_17)
if(MSVC)
  target_compile_options(media_workspace_launcher PRIVATE /EHsc /W4)
  # This stable bootstrap lives outside versions/VERSION, where the app-local
  # MSVC DLLs are installed. It must start on a clean machine before that app.
  set_property(TARGET media_workspace_launcher PROPERTY
    MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
endif()
target_compile_definitions(media_workspace_launcher PRIVATE UNICODE _UNICODE WIN32_LEAN_AND_MEAN NOMINMAX _WIN32_WINNT=0x0A00 WINVER=0x0A00)
# Embedded Flutter builds pass an explicit destination so their cached
# target-directory expression is evaluated here. Standalone installs retain
# their normal relative destination and caller-supplied install prefix.
set(LAUNCHER_RUNTIME_INSTALL_DIR ".")
if(DEFINED STUDIO_WINDOWS_BUNDLE_INSTALL_DIR)
  set(LAUNCHER_RUNTIME_INSTALL_DIR "${STUDIO_WINDOWS_BUNDLE_INSTALL_DIR}")
endif()
install(TARGETS media_workspace_launcher RUNTIME DESTINATION "${LAUNCHER_RUNTIME_INSTALL_DIR}" COMPONENT Runtime)
