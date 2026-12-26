@echo off
rem build.cmd -- build leechcore_device_ku5p.dll and ku5p_selftest.exe (MSVC x64)
setlocal
if not defined VCVARS (
  set "VCVARS=C:\Program Files (x86)\Microsoft Visual Studio\18\BuildTools\VC\Auxiliary\Build\vcvars64.bat"
)
call "%VCVARS%" >nul
if not exist build mkdir build
cd /d "%~dp0"
cl /nologo /O2 /W4 /WX- /D_CRT_SECURE_NO_WARNINGS /Iinclude /Fe:build\ku5p_selftest.exe ku5p_eth.c ku5p_selftest.c winmm.lib
if errorlevel 1 exit /b 1
cl /nologo /O2 /W4 /WX- /LD /D_CRT_SECURE_NO_WARNINGS /Iinclude /Fe:build\leechcore_device_ku5p.dll leechcore_device_ku5p.c ku5p_eth.c /link winmm.lib
if errorlevel 1 exit /b 1
echo BUILD OK
