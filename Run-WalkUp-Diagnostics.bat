@echo off
REM Double-click to open the Walk-Up Diagnostics window.
REM For the FULL check, right-click this file and choose "Run as administrator".
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0WalkUp-Diagnostics-App.ps1"
