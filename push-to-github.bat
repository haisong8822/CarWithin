@echo off
setlocal enabledelayedexpansion
cd /d "%~dp0"

echo ==========================================================
echo  CarWithin - push fix branch to your GitHub
echo ==========================================================
echo.
echo  Before running, make sure you have created an EMPTY repo:
echo    https://github.com/new
echo    Name: CarWithin
echo    Do NOT add README / .gitignore / license
echo.
set /p GHUSER=Your GitHub username: 
if "%GHUSER%"=="" (
  echo No username given, exit.
  pause
  exit /b 1
)

set REPO=%GHUSER%/CarWithin

echo.
echo [1/3] Setting remote to https://github.com/%REPO%.git
git remote remove mine 2>nul
git remote add mine https://github.com/%REPO%.git

echo.
echo [2/3] Current branch:
git branch --show-current

echo.
echo [3/3] Pushing...
echo       If a browser window opens, sign in with your GitHub account.
git push -u mine fix/ninebot-recover

if errorlevel 1 (
  echo.
  echo Push failed. Common causes:
  echo   - The repo %REPO% does not exist yet
  echo   - You cancelled the browser sign-in
  echo   - Username typo
  pause
  exit /b 1
)

echo.
echo ==========================================================
echo  Done.
echo  Branch: https://github.com/%REPO%/tree/fix/ninebot-recover
echo.
echo  Next: add 3 repository secrets, then run the workflow
echo    Settings - Secrets and variables - Actions
echo    IDENTITY_P7B_B64 / IDENTITY_CER_B64 / IDENTITY_X963_B64
echo    (base64 of certificate.p7b / leaf.cer / private.x963)
echo.
echo  Then: Actions - build-unsigned-ipa - Run workflow
echo ==========================================================
pause
