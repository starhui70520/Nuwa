cmake_minimum_required(VERSION 3.21)
project(NuwaPC VERSION 0.3.3 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTORCC ON)
set(CMAKE_AUTOUIC ON)

find_package(Qt6 REQUIRED COMPONENTS Core Gui Widgets Network Sql Test)

set(NUWA_CORE_SOURCES
    src/Models.h
    src/CredentialProtector.h
    src/CredentialProtector.cpp
    src/History.h
    src/History.cpp
    src/DatabaseInternal.h
    src/ChatDatabase.cpp
    src/KnowledgeDatabase.h
    src/KnowledgeDatabase.cpp
    src/AiOrchestrator.h
    src/AiOrchestrator.cpp
    src/Theme.h
    src/Theme.cpp
    src/Dialogs.h
    src/Dialogs.cpp
    src/MessageText.h
    src/MessageText.cpp
    src/MainWindow.h
    src/MainWindow.cpp
)

add_library(NuwaCore STATIC ${NUWA_CORE_SOURCES})
target_include_directories(NuwaCore PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/src)
target_link_libraries(NuwaCore PUBLIC
    Qt6::Core
    Qt6::Gui
    Qt6::Widgets
    Qt6::Network
    Qt6::Sql
)
if (WIN32)
    target_link_libraries(NuwaCore PRIVATE crypt32)
endif()

if (MINGW)
    target_compile_options(NuwaCore PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()

add_executable(NuwaPC WIN32 src/main.cpp)
target_link_libraries(NuwaPC PRIVATE NuwaCore)

add_executable(NuwaPCTests tests/TestCore.cpp)
target_link_libraries(NuwaPCTests PRIVATE NuwaCore Qt6::Test)

add_executable(NuwaCredentialTests tests/TestCredentials.cpp)
target_link_libraries(NuwaCredentialTests PRIVATE NuwaCore Qt6::Test)

add_executable(NuwaPersistenceTests tests/TestPersistence.cpp)
target_link_libraries(NuwaPersistenceTests PRIVATE NuwaCore Qt6::Test)

add_executable(NuwaHistoryTests tests/TestHistory.cpp)
target_link_libraries(NuwaHistoryTests PRIVATE NuwaCore Qt6::Test)

add_executable(NuwaUiVerify tests/VerifyUi.cpp)
target_link_libraries(NuwaUiVerify PRIVATE NuwaCore)

enable_testing()
add_test(NAME NuwaPCTests COMMAND NuwaPCTests -platform offscreen)
add_test(NAME NuwaCredentialTests COMMAND NuwaCredentialTests -platform offscreen)
add_test(NAME NuwaPersistenceTests COMMAND NuwaPersistenceTests -platform offscreen)
add_test(NAME NuwaHistoryTests COMMAND NuwaHistoryTests -platform offscreen)
