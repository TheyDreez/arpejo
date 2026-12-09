@echo off
set "STARTUP=%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup"
set "TARGET=%STARTUP%\MuseBridgeDaemon.bat"
echo @echo off > "%TARGET%"
echo wscript.exe "%~dp0start-daemon.vbs" >> "%TARGET%"
echo Instalado no Startup do Windows: %TARGET%
pause
