cmake_minimum_required(VERSION 3.21)

# Project ----------------------------------------------------------------------

project(mpv-rich-presence
    VERSION 2.11
    LANGUAGES CXX C)

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

add_library(mpv-rich-presence SHARED)

# Options ----------------------------------------------------------------------

option(mpv-rich-presence_INSTALL "Generate target for installing mpv-rich-presence" ${PROJECT_IS_TOP_LEVEL})
option(mpv-rich-presence_CLANG_TIDY "Use clang-tidy on build or for Visual Studio project" false)

# Dependencies -----------------------------------------------------------------

set(CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/cmake" ${CMAKE_MODULE_PATH})

set(DISCORD_SOCIAL_SDK_DIR "" CACHE FILEPATH "path to Discord Social SDK root dir")
if(NOT IS_DIRECTORY "${DISCORD_SOCIAL_SDK_DIR}")
    message(FATAL_ERROR "DISCORD_SOCIAL_SDK_DIR is not set to a directory")
endif()
if(WIN32)
    set(DISCORD_LIB "${DISCORD_SOCIAL_SDK_DIR}/lib/release/discord_partner_sdk.lib")
    set(DISCORD_SHARED_LIB_DIR "${DISCORD_SOCIAL_SDK_DIR}/bin/release")
    set(DISCORD_SHARED_LIB "${DISCORD_SHARED_LIB_DIR}/discord_partner_sdk.dll")
elseif(APPLE)
    set(DISCORD_LIB "${DISCORD_SOCIAL_SDK_DIR}/lib/release/libdiscord_partner_sdk.dylib")
    set(DISCORD_SHARED_LIB_DIR "${DISCORD_SOCIAL_SDK_DIR}/lib/release")
    set(DISCORD_SHARED_LIB "${DISCORD_SHARED_LIB_DIR}/libdiscord_partner_sdk.dylib")
else()
    set(DISCORD_LIB "${DISCORD_SOCIAL_SDK_DIR}/lib/release/libdiscord_partner_sdk.so")
    set(DISCORD_SHARED_LIB_DIR "${DISCORD_SOCIAL_SDK_DIR}/lib/release")
    set(DISCORD_SHARED_LIB "${DISCORD_SHARED_LIB_DIR}/libdiscord_partner_sdk.so")
endif()

include(FetchContent)
FetchContent_Declare(
  anitomy
  GIT_REPOSITORY https://github.com/erengy/anitomy.git
  GIT_TAG a538eff670cb4666f8395cf66a9c29a535f2c383
)
FetchContent_MakeAvailable(anitomy)

if(NOT TARGET anitomy)
  file(GLOB_RECURSE ANITOMY_SOURCES "${anitomy_SOURCE_DIR}/anitomy/*.cpp")
  add_library(anitomy STATIC ${ANITOMY_SOURCES})
  target_include_directories(anitomy PUBLIC "${anitomy_SOURCE_DIR}")
endif()
# The plugin is a shared library, so code linked into it must be position-independent on Linux.
set_target_properties(anitomy PROPERTIES POSITION_INDEPENDENT_CODE ON)

find_package(unofficial-sqlite3 CONFIG REQUIRED)
find_package(cpr CONFIG REQUIRED)
find_package(nlohmann_json CONFIG REQUIRED)
find_package(Boost CONFIG REQUIRED COMPONENTS dll)
find_package(pcre2 CONFIG REQUIRED)
find_package(unofficial-utf8proc CONFIG REQUIRED)

# Recognition knows nothing about mpv or Discord, so its tests can run it on its own.
add_library(mpv-rich-presence_recognition STATIC
    src/recognition/text.cpp
    src/recognition/name.cpp
    src/recognition/score.cpp
    src/recognition/titles.cpp
    src/recognition/spacing.cpp
    src/recognition/anime_match.cpp
    src/recognition/film_match.cpp
    src/recognition/music_match.cpp
    src/recognition/recognize.cpp
    src/recognition/web.cpp)
set_target_properties(mpv-rich-presence_recognition PROPERTIES CXX_STANDARD 20 CXX_EXTENSIONS OFF POSITION_INDEPENDENT_CODE ON)
target_include_directories(mpv-rich-presence_recognition PUBLIC include)
target_link_libraries(mpv-rich-presence_recognition PUBLIC nlohmann_json::nlohmann_json
    PRIVATE PCRE2::8BIT utf8proc unofficial::sqlite3::sqlite3)
if(MSVC)
    target_compile_options(mpv-rich-presence_recognition PUBLIC /utf-8)
endif()

# The name lists become one read-only SQLite file, stored the way the plugin asks for names.
add_executable(make-titles tools/make_titles.cpp)
target_compile_features(make-titles PRIVATE cxx_std_20)
target_link_libraries(make-titles PRIVATE mpv-rich-presence_recognition unofficial::sqlite3::sqlite3)
set(TITLES_FILE "${CMAKE_CURRENT_BINARY_DIR}/titles.sqlite3")
file(GLOB TITLE_LISTS CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/data/*")
add_custom_command(OUTPUT "${TITLES_FILE}"
    COMMAND make-titles "${CMAKE_CURRENT_SOURCE_DIR}/data" "${TITLES_FILE}"
    DEPENDS make-titles ${TITLE_LISTS} VERBATIM)
add_custom_target(titles ALL DEPENDS "${TITLES_FILE}")
find_package(CMakeRC CONFIG REQUIRED)
    cmrc_add_resource_library(mpv-rich-presence_resources
        ALIAS mpv-rich-presence::rc
        NAMESPACE mpvrp
        WHENCE "${DISCORD_SHARED_LIB_DIR}"
        PREFIX discord_social_sdk
        "${DISCORD_SHARED_LIB}")

# Source -----------------------------------------------------------------------

set(mpv-rich-presence_HPP
    anime_recognition
    anilist_parser
    discord_api
    discord_utils
    lease_manager
    mpv_utils
    profiles
    rich_presence_state
    settings_rules
    string_utils)

set(mpv-rich-presence_CPP
    anime_recognition
    activity
    publish_activity
    store
    anilist_parser
    discord_utils
    lease_manager
    mpv_rich_presence
    mpv_utils
    profiles
    settings_rules
    string_utils)

set(mpv-rich-presence_LUA
    rich-presence-conf)

set(mpv-rich-presence_CONF
    rich-presence)

list(TRANSFORM mpv-rich-presence_HPP
    PREPEND "include/mpv_rich_presence/")
list(TRANSFORM mpv-rich-presence_HPP
    APPEND ".hpp")

list(TRANSFORM mpv-rich-presence_CPP
    PREPEND "src/")
list(TRANSFORM mpv-rich-presence_CPP
    APPEND ".cpp")

list(TRANSFORM mpv-rich-presence_LUA
    PREPEND "scripts/")
list(TRANSFORM mpv-rich-presence_LUA
    APPEND ".lua")

list(TRANSFORM mpv-rich-presence_CONF
    PREPEND "script-opts/")
list(TRANSFORM mpv-rich-presence_CONF
    APPEND ".conf")

# Target mpv-rich-presence -----------------------------------------------------

set(CLANG_TIDY_FLAGS -checks=modernize-*,readability-*,-readability-braces-around-statements,-readability-identifier-length,-readability-magic-numbers,-readability-redundant-member-init,-readability-redundant-string-init,-clang-diagnostic-unused-command-line-argument)

set_target_properties(mpv-rich-presence PROPERTIES
    CXX_EXTENSIONS OFF
    CXX_STANDARD 20
    OUTPUT_NAME "rich-presence"
    PREFIX ""
    POSITION_INDEPENDENT_CODE ON)

if(mpv-rich-presence_CLANG_TIDY)
    set_target_properties(mpv-rich-presence PROPERTIES
        CXX_CLANG_TIDY "clang-tidy ${CLANG_TIDY_FLAGS}")

    if(MSVC)
        find_program(CLANG_TIDY_EXE clang-tidy)

        set_target_properties(mpv-rich-presence PROPERTIES
            VS_GLOBAL_EnableClangTidyCodeAnalysis true
            VS_GLOBAL_ClangTidyToolExe "${CLANG_TIDY_EXE}"
            VS_GLOBAL_ClangTidyChecks "${CLANG_TIDY_FLAGS}")
    endif()
endif()

if(WIN32)
    target_compile_definitions(mpv-rich-presence PRIVATE MPV_CPLUGIN_DYNAMIC_SYM)
endif()
# The project version is the single source for the plugin, the package and provider User-Agents.
target_compile_definitions(mpv-rich-presence PRIVATE MPVRP_VERSION="${PROJECT_VERSION}")

target_sources(mpv-rich-presence PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/${mpv-rich-presence_HPP}
    ${CMAKE_CURRENT_SOURCE_DIR}/${mpv-rich-presence_CPP})

target_include_directories(mpv-rich-presence PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
    "${DISCORD_SOCIAL_SDK_DIR}/include"
    "${CMAKE_CURRENT_SOURCE_DIR}/thirdparty/mpv/include")

target_link_libraries(mpv-rich-presence PRIVATE
    Boost::dll
    Boost::headers
    mpv-rich-presence::rc
    anitomy
    unofficial::sqlite3::sqlite3
    cpr::cpr
    nlohmann_json::nlohmann_json
    )


# Target mpv-rich-presence::rc -------------------------------------------------

set_target_properties(mpv-rich-presence_resources PROPERTIES
    POSITION_INDEPENDENT_CODE ON)

# IDE --------------------------------------------------------------------------

source_group(TREE ${CMAKE_CURRENT_SOURCE_DIR}
    FILES ${CMAKE_CURRENT_SOURCE_DIR}/${mpv-rich-presence_HPP}
          ${CMAKE_CURRENT_SOURCE_DIR}/${mpv-rich-presence_CPP})

if(MSVC)
    set_property(DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}" PROPERTY VS_STARTUP_PROJECT mpv-rich-presence)
endif()

# Install ----------------------------------------------------------------------

set(mpv-rich-presence_INSTALL_DIR "mpv-rich-presence")
set(mpv-rich-presence_INSTALL_SCRIPTS "${mpv-rich-presence_INSTALL_DIR}/scripts")
set(mpv-rich-presence_INSTALL_SCRIPT_OPTS "${mpv-rich-presence_INSTALL_DIR}/script-opts")

if (mpv-rich-presence_INSTALL AND NOT CMAKE_SKIP_INSTALL_RULES)
    install(TARGETS mpv-rich-presence
        LIBRARY DESTINATION "${mpv-rich-presence_INSTALL_SCRIPTS}"
        RUNTIME DESTINATION "${mpv-rich-presence_INSTALL_SCRIPTS}")

    install(FILES ${mpv-rich-presence_LUA}
        DESTINATION "${mpv-rich-presence_INSTALL_SCRIPTS}/mpv-rich-presence" RENAME main.lua)

    install(FILES ${mpv-rich-presence_CONF}
        DESTINATION "${mpv-rich-presence_INSTALL_SCRIPT_OPTS}")

    install(FILES
            "${CMAKE_CURRENT_SOURCE_DIR}/LICENSE"
            "${CMAKE_CURRENT_SOURCE_DIR}/NOTICE"
        DESTINATION "${mpv-rich-presence_INSTALL_DIR}")

    install(DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/script-modules/mpv-rich-presence/"
        DESTINATION "${mpv-rich-presence_INSTALL_SCRIPTS}/mpv-rich-presence/modules" PATTERN "__pycache__" EXCLUDE)

    install(DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/licenses"
        DESTINATION "${mpv-rich-presence_INSTALL_DIR}")
endif()

# Tests ------------------------------------------------------------------------

option(mpv-rich-presence_BUILD_TESTS "Build regression test suite" ON)
if(mpv-rich-presence_BUILD_TESTS)
    enable_testing()

    add_executable(rich-presence-tests
        tests/regression_tests.cpp
        src/string_utils.cpp
        src/anilist_parser.cpp
        src/lease_manager.cpp
    )
    set_target_properties(rich-presence-tests PROPERTIES
        CXX_STANDARD 20
        CXX_EXTENSIONS OFF
    )
    target_include_directories(rich-presence-tests PRIVATE
        "${CMAKE_CURRENT_SOURCE_DIR}/include"
    )
    target_link_libraries(rich-presence-tests PRIVATE
        nlohmann_json::nlohmann_json
    )

    add_test(NAME rich-presence-regressions COMMAND rich-presence-tests)
    set_tests_properties(rich-presence-regressions PROPERTIES TIMEOUT 30)

    find_package(Python3 COMPONENTS Interpreter)
    if(Python3_Interpreter_FOUND)
        add_test(NAME account-and-tracking COMMAND "${Python3_EXECUTABLE}" -B "${CMAKE_CURRENT_SOURCE_DIR}/tests/account_tests.py")
        add_test(NAME lastfm-scrobbling COMMAND "${Python3_EXECUTABLE}" -B "${CMAKE_CURRENT_SOURCE_DIR}/tests/lastfm_tests.py")
        add_test(NAME list-conversions COMMAND "${Python3_EXECUTABLE}" -B "${CMAKE_CURRENT_SOURCE_DIR}/tests/listsync_tests.py")
        add_test(NAME list-sites COMMAND "${Python3_EXECUTABLE}" -B "${CMAKE_CURRENT_SOURCE_DIR}/tests/sites_tests.py")
    endif()

    add_executable(recognition-replay tests/recognition_replay.cpp
        src/live_web.cpp src/media_lookup.cpp src/sidecars.cpp src/store.cpp src/string_utils.cpp)
    target_compile_features(recognition-replay PRIVATE cxx_std_20)
    target_link_libraries(recognition-replay PRIVATE mpv-rich-presence_recognition cpr::cpr unofficial::sqlite3::sqlite3)
    add_dependencies(recognition-replay titles)
    if(Python3_Interpreter_FOUND)
        add_test(NAME automatic-recognition COMMAND "${Python3_EXECUTABLE}" -B
            "${CMAKE_CURRENT_SOURCE_DIR}/tests/recognition_suite.py" "$<TARGET_FILE:recognition-replay>"
            "${CMAKE_CURRENT_BINARY_DIR}/titles.sqlite3")
    endif()

    add_executable(recognition-compare tests/recognition_compare.cpp)
    target_compile_features(recognition-compare PRIVATE cxx_std_20)
    target_link_libraries(recognition-compare PRIVATE mpv-rich-presence_recognition unofficial::sqlite3::sqlite3)

    add_executable(lookup-tests tests/lookup_tests.cpp src/live_web.cpp src/store.cpp src/string_utils.cpp)
    target_compile_features(lookup-tests PRIVATE cxx_std_20)
    target_link_libraries(lookup-tests PRIVATE mpv-rich-presence_recognition cpr::cpr unofficial::sqlite3::sqlite3)
    add_test(NAME internet-lookups COMMAND lookup-tests)
    add_executable(media-lookup-tests tests/media_lookup_tests.cpp
        src/live_web.cpp src/media_lookup.cpp src/sidecars.cpp src/store.cpp src/string_utils.cpp)
    target_compile_features(media-lookup-tests PRIVATE cxx_std_20)
    target_link_libraries(media-lookup-tests PRIVATE mpv-rich-presence_recognition cpr::cpr unofficial::sqlite3::sqlite3)
    add_test(NAME media-lookup COMMAND media-lookup-tests)
    add_executable(lookup-worker-tests tests/lookup_worker_tests.cpp src/lookup_worker.cpp
        src/live_web.cpp src/media_lookup.cpp src/sidecars.cpp src/store.cpp src/string_utils.cpp)
    target_compile_features(lookup-worker-tests PRIVATE cxx_std_20)
    target_link_libraries(lookup-worker-tests PRIVATE mpv-rich-presence_recognition cpr::cpr unofficial::sqlite3::sqlite3)
    add_test(NAME lookup-worker COMMAND lookup-worker-tests)

    add_library(recording-sdk SHARED tests/recording_sdk.cpp)
    set_target_properties(recording-sdk PROPERTIES WINDOWS_EXPORT_ALL_SYMBOLS ON)
    target_include_directories(recording-sdk PRIVATE "${DISCORD_SOCIAL_SDK_DIR}/include")
    target_link_libraries(recording-sdk PRIVATE nlohmann_json::nlohmann_json)
    add_executable(activity-tests tests/activity_tests.cpp src/activity.cpp src/string_utils.cpp
        src/store.cpp src/discord_utils.cpp src/publish_activity.cpp src/profiles.cpp src/settings_rules.cpp
        src/anime_recognition.cpp src/anilist_parser.cpp)
    target_compile_features(activity-tests PRIVATE cxx_std_20)
    target_include_directories(activity-tests PRIVATE include thirdparty/mpv/include "${DISCORD_SOCIAL_SDK_DIR}/include")
    target_link_libraries(activity-tests PRIVATE anitomy Boost::dll unofficial::sqlite3::sqlite3 nlohmann_json::nlohmann_json)
    add_test(NAME original-sdk-calls COMMAND activity-tests $<TARGET_FILE:recording-sdk>
        "${CMAKE_CURRENT_SOURCE_DIR}/tests/original-calls.json")
endif()
