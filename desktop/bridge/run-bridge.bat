@echo off
rem Launcher for the ScreenBridge Java ADB bridge (Windows).
rem Usage: run-bridge.bat <listen-port>
set ROOT=%~dp0
set JAVA_EXE=java
if defined JAVA_HOME if exist "%JAVA_HOME%\bin\java.exe" set JAVA_EXE=%JAVA_HOME%\bin\java.exe
"%JAVA_EXE%" -cp "%ROOT%out;%ROOT%out\*" io.screenbridge.bridge.SbBridge %1
