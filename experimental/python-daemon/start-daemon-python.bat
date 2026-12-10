@echo off
REM Inicia o bridge-daemon Python sem janela de console.
REM Rode uma vez a mao para ver os logs: python bridge-daemon.py
pythonw.exe "%~dp0bridge-daemon.py"
