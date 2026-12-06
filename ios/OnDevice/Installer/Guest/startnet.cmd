@echo off
wpeinit
echo list disk > X:\disks.txt
diskpart /s X:\disks.txt > X:\disklist.txt
set "TARGET_DISK="
for /f "tokens=1,2,3,4,5" %%a in (X:\disklist.txt) do (
  if /i "%%a"=="Disk" if /i "%%d %%e"=="32 GB" set "TARGET_DISK=%%b"
)
if not defined TARGET_DISK goto failed

set "IMAGE="
for %%l in (C D E F G H I J K L M N O P Q R T U V Y Z) do (
  if exist %%l:\sources\install.wim set "IMAGE=%%l:\sources\install.wim"
)
if not defined IMAGE goto failed

(
  echo select disk %TARGET_DISK%
  echo clean
  echo convert gpt
  echo create partition efi size=100
  echo format quick fs=fat32 label="System"
  echo assign letter=S
  echo create partition msr size=16
  echo create partition primary
  echo format quick fs=ntfs label="Windows"
  echo assign letter=W
) > X:\partition.txt
diskpart /s X:\partition.txt || goto failed
echo Applying Windows 11 to the virtual disk...
dism /Apply-Image /ImageFile:%IMAGE% /Index:1 /ApplyDir:W:\ || goto failed

mkdir W:\Windows\Panther
copy /y "%~dp0unattend_panther.xml" W:\Windows\Panther\unattend.xml || goto failed
copy /y "%~dp0winios-finish.cmd" W:\Windows\System32\winios-finish.cmd || goto failed
xcopy /e /i /y "%~dp0netkvm" W:\Drivers\netkvm || goto failed
echo Staging the virtual Ethernet driver...
dism /Image:W:\ /Add-Driver /Driver:W:\Drivers\netkvm\netkvm.inf /LogPath:W:\Drivers\netkvm_dism.log
if errorlevel 1 echo Driver staging failed. Windows will retry after first sign-in.

reg load HKLM\OFFSYS W:\Windows\System32\config\SYSTEM || goto failed
reg add HKLM\OFFSYS\ControlSet001\Control\BitLocker /v PreventDeviceEncryption /t REG_DWORD /d 1 /f
reg unload HKLM\OFFSYS
reg load HKLM\OFFSOFT W:\Windows\System32\config\SOFTWARE || goto failed
reg add HKLM\OFFSOFT\Microsoft\Windows\CurrentVersion\OOBE /v BypassNRO /t REG_DWORD /d 1 /f
reg unload HKLM\OFFSOFT

bcdboot W:\Windows /s S: /f UEFI || goto failed
bcdedit /store S:\EFI\Microsoft\Boot\BCD /set {default} recoveryenabled no
bcdedit /store S:\EFI\Microsoft\Boot\BCD /set {default} bootmenupolicy standard
echo Windows iOS image applied> S:\WINIOS1.OK
wpeutil shutdown
exit /b

:failed
echo Windows iOS could not apply the Windows image.
wpeutil shutdown
