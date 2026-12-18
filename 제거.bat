@echo off
powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile -NoExit -Command Stop-ScheduledTask PhoneFileServer; Unregister-ScheduledTask PhoneFileServer -Confirm:$false; Write-Host Removed'"
