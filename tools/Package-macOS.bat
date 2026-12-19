@echo off
python -B "%~dp0package_local.py" macos %*
exit /b %errorlevel%
