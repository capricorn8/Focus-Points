@echo off
python -B "%~dp0package_local.py" windows %*
exit /b %errorlevel%
