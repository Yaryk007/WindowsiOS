@echo off
powercfg /h off
powercfg /change monitor-timeout-ac 0
powercfg /change standby-timeout-ac 0
pnputil /add-driver C:\Drivers\netkvm\netkvm.inf /install > C:\Drivers\netkvm_install.log 2>&1

rem Choose an unused drive letter for the installed guest's EFI partition.
for %%d in (S R T U V Y Z) do (
  if not exist %%d:\ (
    mountvol %%d: /S
    if not errorlevel 1 (
      if exist %%d:\WINIOS1.OK (
        echo Windows iOS first sign-in complete> %%d:\WINIOS2.OK
        mountvol %%d: /D
        shutdown /s /t 2 /f
        exit /b
      )
      mountvol %%d: /D
    )
  )
)
shutdown /s /t 2 /f
