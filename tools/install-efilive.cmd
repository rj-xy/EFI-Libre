@echo off
rem Runs once at first logon (from autounattend.xml): installs EFILive V8 from this CD.
rem Setup Factory installers take /S for a silent install.
set log=C:\efilive-install.log
echo %date% %time% start from %~dp0 >> %log%
for %%f in ("%~dp0EFILiveV8*_Setup.exe") do (
  echo installing %%~nxf >> %log%
  start /wait "" "%%f" /S
  echo exit code %errorlevel% >> %log%
)
echo %date% %time% done >> %log%
