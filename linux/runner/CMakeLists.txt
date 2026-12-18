cmake_minimum_required(VERSION 3.13)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
set(MEDLINK_RDP_NATIVE_DIR "${CMAKE_SOURCE_DIR}/../packages/medlink_rdp_darwin/darwin/engine")

add_executable(${BINARY_NAME}
  "main.cc"
  "my_application.cc"
  "async_method_call.cc"
  "process_utils.cc"
  "route_manager_plugin.cc"
  "rdp_launcher_plugin.cc"
  "${MEDLINK_RDP_NATIVE_DIR}/rdp_engine.cc"
  "rdp_audio.cc"
  "rdp_session_plugin.cc"
  "network_diagnostics_plugin.cc"
  "wifi_manager_plugin.cc"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the application ID.
add_definitions(-DAPPLICATION_ID="${APPLICATION_ID}")

# Add dependency libraries. Add any application-specific dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter)
target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::GTK)

# Optional embedded FreeRDP backend. When the development packages are not
# installed the app still builds and the embedded session reports an error.
# Pass -DMEDLINK_REQUIRE_FREERDP=ON to make packaging builds fail instead.
option(MEDLINK_REQUIRE_FREERDP "Fail the build when FreeRDP is missing" OFF)
# `flutter build linux` does not forward -D flags, so the packaging scripts
# configure this through the environment. Without it the option was dead code
# and a release bundle could ship without the embedded engine while still
# claiming to be an embedded build.
if(DEFINED ENV{MEDLINK_REQUIRE_FREERDP}
   AND NOT "$ENV{MEDLINK_REQUIRE_FREERDP}" STREQUAL "")
  if("$ENV{MEDLINK_REQUIRE_FREERDP}" MATCHES "^(1|ON|on|true|TRUE|yes|YES)$")
    set(MEDLINK_REQUIRE_FREERDP ON CACHE BOOL "" FORCE)
    message(STATUS "MEDLINK_REQUIRE_FREERDP=ON (from environment)")
  endif()
endif()
pkg_check_modules(FREERDP3 IMPORTED_TARGET freerdp3)
pkg_check_modules(WINPR3 IMPORTED_TARGET winpr3)
# The client library provides freerdp_client_load_channels() and
# freerdp_client_add_static_channel(), used to enable the cliprdr channel.
pkg_check_modules(FREERDP_CLIENT3 IMPORTED_TARGET freerdp-client3)
if(FREERDP3_FOUND AND WINPR3_FOUND AND FREERDP_CLIENT3_FOUND)
  message(STATUS "Embedded RDP enabled (FreeRDP ${FREERDP3_VERSION})")
  target_compile_definitions(${BINARY_NAME} PRIVATE MEDLINK_HAVE_FREERDP=1)
  target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::FREERDP3
    PkgConfig::FREERDP_CLIENT3 PkgConfig::WINPR3 ${CMAKE_DL_LIBS})
elseif(MEDLINK_REQUIRE_FREERDP)
  message(FATAL_ERROR "MEDLINK_REQUIRE_FREERDP=ON but freerdp3/winpr3/freerdp-client3 development packages were not found")
else()
  message(STATUS "Embedded RDP disabled: freerdp3/winpr3 development packages not found")
endif()

target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}"
  "${MEDLINK_RDP_NATIVE_DIR}")

# Native smoke test for the embedded engine. It only needs a closed local port,
# so it can run in CI without an RDP server (`ctest --test-dir build/linux/x64/release`).
if(FREERDP3_FOUND AND WINPR3_FOUND AND FREERDP_CLIENT3_FOUND)
  option(MEDLINK_BUILD_ENGINE_TESTS "Build the native RDP engine smoke test" ON)
  if(MEDLINK_BUILD_ENGINE_TESTS)
    enable_testing()
    add_executable(rdp_engine_smoke_test
      "rdp_engine_smoke_test.cc"
      "${MEDLINK_RDP_NATIVE_DIR}/rdp_engine.cc"
      "rdp_audio.cc"
    )
    apply_standard_settings(rdp_engine_smoke_test)
    target_include_directories(rdp_engine_smoke_test PRIVATE "${CMAKE_SOURCE_DIR}"
      "${MEDLINK_RDP_NATIVE_DIR}")
    target_compile_definitions(rdp_engine_smoke_test PRIVATE MEDLINK_HAVE_FREERDP=1)
    target_link_libraries(rdp_engine_smoke_test PRIVATE
      PkgConfig::FREERDP3 PkgConfig::FREERDP_CLIENT3 PkgConfig::WINPR3 pthread
      ${CMAKE_DL_LIBS})
    add_test(NAME rdp_engine_smoke COMMAND rdp_engine_smoke_test)

    add_executable(rdp_engine_stress_test
      "rdp_engine_stress_test.cc"
      "${MEDLINK_RDP_NATIVE_DIR}/rdp_engine.cc"
      "rdp_audio.cc"
    )
    apply_standard_settings(rdp_engine_stress_test)
    target_include_directories(rdp_engine_stress_test PRIVATE "${CMAKE_SOURCE_DIR}"
      "${MEDLINK_RDP_NATIVE_DIR}")
    target_compile_definitions(rdp_engine_stress_test PRIVATE MEDLINK_HAVE_FREERDP=1)
    target_link_libraries(rdp_engine_stress_test PRIVATE
      PkgConfig::FREERDP3 PkgConfig::FREERDP_CLIENT3 PkgConfig::WINPR3 pthread
      ${CMAKE_DL_LIBS})
    add_test(NAME rdp_engine_stress COMMAND rdp_engine_stress_test)

    add_executable(rdp_engine_e2e_test
      "rdp_engine_e2e_test.cc"
      "${MEDLINK_RDP_NATIVE_DIR}/rdp_engine.cc"
      "rdp_audio.cc"
    )
    apply_standard_settings(rdp_engine_e2e_test)
    target_include_directories(rdp_engine_e2e_test PRIVATE "${CMAKE_SOURCE_DIR}"
      "${MEDLINK_RDP_NATIVE_DIR}")
    target_compile_definitions(rdp_engine_e2e_test PRIVATE MEDLINK_HAVE_FREERDP=1)
    target_link_libraries(rdp_engine_e2e_test PRIVATE
      PkgConfig::FREERDP3 PkgConfig::FREERDP_CLIENT3 PkgConfig::WINPR3 pthread
      ${CMAKE_DL_LIBS})
    add_test(NAME rdp_engine_e2e COMMAND rdp_engine_e2e_test)
  endif()
endif()
