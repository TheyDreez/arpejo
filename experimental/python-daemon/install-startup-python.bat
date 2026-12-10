@echo off
REM Instala o daemon Python para iniciar ao logar (pasta Startup, sem admin).
set "TARGET=%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\antigravity-bridge-python.bat"
echo @echo off > "%TARGET%"
echo pythonw.exe "%~dp0bridge-daemon.py" >> "%TARGET%"
echo Instalado. O daemon Python vai iniciar no proximo login.
echo Para iniciar agora, rode start-daemon-python.bat
pause
