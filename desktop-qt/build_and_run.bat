@echo off
setlocal
set "QT_DIR=C:\Qt\6.8.3\mingw_64"
set "MINGW_BIN=C:\Qt\Tools\mingw1310_64\bin"
set "CMAKE_EXE=C:\Qt\Tools\CMake_64\bin\cmake.exe"
set "NINJA_EXE=C:\Qt\Tools\Ninja\ninja.exe"
set "PATH=%QT_DIR%\bin;%MINGW_BIN%;C:\Qt\Tools\Ninja;%PATH%"

cd /d "%~dp0"
if not exist "build\NuwaPC.exe" (
    "%CMAKE_EXE%" -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH="%QT_DIR%" -DCMAKE_MAKE_PROGRAM="%NINJA_EXE%" -DCMAKE_C_COMPILER="%MINGW_BIN%\gcc.exe" -DCMAKE_CXX_COMPILER="%MINGW_BIN%\g++.exe"
    if errorlevel 1 exit /b 1
    "%CMAKE_EXE%" --build build --target NuwaPC -j
    if errorlevel 1 exit /b 1
    "%QT_DIR%\bin\windeployqt.exe" --release --no-translations --no-opengl-sw "build\NuwaPC.exe"
)
start "" "build\NuwaPC.exe"
