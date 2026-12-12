@echo off
rem Walk-Up Diagnostics - check-only pilot mode.
rem The Optimize button is hidden and Optimize cannot run.
rem Right-click and choose "Run as administrator" for the full check.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0WalkUp-Diagnostics-App.ps1" -CheckOnly
