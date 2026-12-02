#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    WinForge - конструктор облегчённых и приватных образов Windows 10 Pro / Windows 11 из официального ISO.

.DESCRIPTION
    Берёт оригинальный ISO от Microsoft, вырезает лишнее, отключает телеметрию, настраивает систему
    по профилю (profiles\*.json) и собирает готовый загрузочный ISO через oscdimg.

    Запускать в Windows PowerShell 5.1 (powershell.exe) от администратора.
    Нужен oscdimg.exe (Windows ADK -> Deployment Tools) в PATH, рядом со скриптом или в стандартной папке ADK.

.EXAMPLE
    .\WinForge.ps1
    Интерактивный режим: спросит ISO, профиль, редакцию и имя пользователя.

.EXAMPLE
    .\WinForge.ps1 -IsoPath D:\ -BuildProfile extreme -Edition Pro -UserName Admin
    ISO уже смонтирован как диск D:.

.EXAMPLE
    .\WinForge.ps1 -IsoPath C:\ISO\Win11.iso -BuildProfile balanced -Unattended -KeepApps Microsoft.WindowsCalculator
    Полностью автоматическая сборка, ISO монтируется сам, калькулятор оставляем.

.EXAMPLE
    .\WinForge.ps1 -IsoPath C:\ISO\Win10.iso -ListEditions
    Показать редакции в образе и выйти.
#>
[CmdletBinding()]
param(
    [Alias('Iso')]     [string]$IsoPath,          # путь к .iso ИЛИ буква смонтированного диска (D:\)
    [Alias('Profile')] [string]$BuildProfile,     # имя профиля из profiles\ или путь к .json
    [string]$Edition,                             # индекс или часть названия (Pro). По умолчанию - Pro
    [string]$Output,                              # куда сохранить итоговый ISO
    [string]$WorkDir = 'C:\WinForge',             # рабочая папка (без пробелов, нужно ~25 ГБ)
    [ValidateSet('esd', 'wim')][string]$Format = 'esd',
    [string]$UserName,                            # локальный пользователь в autounattend.xml
    [string]$Password,                            # пароль (пусто = без пароля)
    [string]$Locale,                              # например ru-RU, en-US (раскладка/регион в OOBE)
    [string]$TimeZone,                            # например "Russian Standard Time"
    [string]$VerifyHash,                          # ожидаемый SHA256 исходного ISO (только для файла .iso)
    [string[]]$KeepApps,                          # шаблоны приложений, которые НЕ удалять
    [string[]]$RemoveApps,                        # дополнительные шаблоны приложений на удаление
    [switch]$Hdd,                                 # целевой диск - HDD: не отключать SysMain
    [switch]$NoBypass,                            # не добавлять обход TPM/RAM/SecureBoot (только Windows 11)
    [switch]$KeepWorkDir,                         # не удалять рабочую папку после сборки
    [switch]$Unattended,                          # без вопросов
    [switch]$ListEditions,                        # показать редакции в ISO и выйти
    [switch]$ListProfiles,                        # показать профили и выйти
    [switch]$Cleanup                              # аварийная очистка: размонтировать образы, выгрузить кусты, удалить WorkDir
)

$script:Version     = '1.0.0'
$ErrorActionPreference = 'Continue'   # stderr нативных команд не должен ронять скрипт; критичное бросает throw явно
$script:Root        = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$script:ProfilesDir = Join-Path $script:Root 'profiles'
$script:StepNo      = 0
$script:StepTotal   = 13

$script:Report = [pscustomobject]@{
    RemovedApps  = New-Object System.Collections.ArrayList
    FailedApps   = New-Object System.Collections.ArrayList
    Capabilities = New-Object System.Collections.ArrayList
    Services     = New-Object System.Collections.ArrayList
    Tasks        = New-Object System.Collections.ArrayList
    TweakCount   = 0
    RegFail      = 0
}

# ============================================================ Утилиты
function Say  { param([string]$m, [string]$c = 'Gray') Write-Host ("[{0}] {1}" -f (Get-Date -Format HH:mm:ss), $m) -ForegroundColor $c }
function Warn { param([string]$m) Say $m 'Yellow' }
function Ok   { param([string]$m) Say $m 'Green' }

function Step {
    param([string]$Text)
    $script:StepNo++
    $pct = [math]::Min(100, [int](100 * $script:StepNo / $script:StepTotal))
    Write-Progress -Activity "WinForge $($script:Version)" -Status $Text -PercentComplete $pct
    Say ("[{0}/{1}] {2}" -f $script:StepNo, $script:StepTotal, $Text) 'Cyan'
}

# Запуск нативной команды без шума в консоли и транскрипте, возвращает код выхода
function Run {
    param([string]$Exe, [string[]]$CmdArgs)
    $null = & $Exe @CmdArgs 2>&1
    return $LASTEXITCODE
}

function Dism {
    param([string[]]$CmdArgs)
    $o = & dism.exe @CmdArgs 2>&1
    if ($LASTEXITCODE -ne 0) { $o | Write-Host; throw "DISM код $LASTEXITCODE : dism $($CmdArgs -join ' ')" }
}

function Reg-Set {
    param([string]$Key, [string]$Name, $Value, [string]$Type = 'REG_DWORD')
    if ($Name -eq '(default)') { $ra = @('add', $Key, '/ve', '/t', $Type, '/d', [string]$Value, '/f') }
    else                       { $ra = @('add', $Key, '/v', $Name, '/t', $Type, '/d', [string]$Value, '/f') }
    if ((Run 'reg.exe' $ra) -ne 0) { Warn "reg add не удался: $Key\$Name"; $script:Report.RegFail++ }
}
function Reg-Del    { param([string]$Key) $null = Run 'reg.exe' @('delete', $Key, '/f') }
function Reg-DelVal { param([string]$Key, [string]$Name) $null = Run 'reg.exe' @('delete', $Key, '/v', $Name, '/f') }
function Reg-Exists { param([string]$Key) return ((Run 'reg.exe' @('query', $Key)) -eq 0) }

function Load-Hive {
    param([string]$Name, [string]$File)
    if ((Run 'reg.exe' @('load', "HKLM\$Name", $File)) -ne 0) { throw "Не удалось загрузить куст реестра: $File" }
}
function Unload-Hive {
    param([string]$Name)
    for ($i = 0; $i -lt 10; $i++) {
        [gc]::Collect()
        if ((Run 'reg.exe' @('unload', "HKLM\$Name")) -eq 0) { return }
        Start-Sleep -Seconds 1
    }
    Warn "Не удалось выгрузить куст $Name"
}

function Remove-Forced {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    if (Test-Path -LiteralPath $Path -PathType Container) {
        $null = Run 'takeown.exe' @('/f', $Path, '/r', '/d', 'Y')
        $null = Run 'icacls.exe'  @($Path, '/grant', '*S-1-5-32-544:(F)', '/t', '/c')
    } else {
        $null = Run 'takeown.exe' @('/f', $Path)
        $null = Run 'icacls.exe'  @($Path, '/grant', '*S-1-5-32-544:(F)', '/c')
    }
    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
}

function Find-Oscdimg {
    $cands = @(
        (Get-Command oscdimg.exe -ErrorAction SilentlyContinue).Source,
        (Join-Path $script:Root 'oscdimg.exe'),
        "${env:ProgramFiles(x86)}\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg\oscdimg.exe",
        "${env:ProgramFiles(x86)}\Windows Kits\11\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg\oscdimg.exe"
    )
    $cands | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
}

function Show-Banner {
    Write-Host ''
    Write-Host "  WinForge v$($script:Version)  -  Windows 10 Pro / 11 image builder" -ForegroundColor Cyan
    Write-Host '  Только официальные ISO Microsoft. Для личного использования.' -ForegroundColor DarkGray
    Write-Host ''
}

# ============================================================ Профили
function Merge-Object {
    param($Base, $Over)
    foreach ($p in $Over.PSObject.Properties) {
        if ($p.Name -eq 'extends') { continue }
        $bp = $Base.PSObject.Properties[$p.Name]
        if ($bp -and ($bp.Value -is [pscustomobject]) -and ($p.Value -is [pscustomobject])) {
            Merge-Object $bp.Value $p.Value
        } elseif ($bp) {
            $bp.Value = $p.Value
        } else {
            $Base | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value
        }
    }
}

function Import-BuildProfile {
    param([string]$NameOrPath, [int]$Depth = 0)
    if ($Depth -gt 5) { throw 'Слишком глубокая цепочка extends в профилях' }
    if (Test-Path -LiteralPath $NameOrPath -PathType Leaf) { $file = (Resolve-Path -LiteralPath $NameOrPath).Path }
    else { $file = Join-Path $script:ProfilesDir ($NameOrPath + '.json') }
    if (-not (Test-Path -LiteralPath $file)) { throw "Профиль не найден: $NameOrPath" }
    try { $obj = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { throw "Ошибка чтения JSON профиля $file : $($_.Exception.Message)" }
    if ($obj.extends) {
        $baseDir = Split-Path $file -Parent
        $parent = Join-Path $baseDir ($obj.extends + '.json')
        $base = Import-BuildProfile $(if (Test-Path $parent) { $parent } else { $obj.extends }) ($Depth + 1)
        Merge-Object $base $obj
        $obj = $base
    }
    if (-not $obj.tweaks) { $obj | Add-Member -NotePropertyName tweaks -NotePropertyValue ([pscustomobject]@{}) }
    return $obj
}

function Show-Profiles {
    Write-Host 'Доступные профили:' -ForegroundColor Cyan
    $files = @(Get-ChildItem $script:ProfilesDir -Filter *.json -ErrorAction SilentlyContinue)
    foreach ($f in $files) {
        try { $o = Get-Content $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { continue }
        Write-Host ("  {0,-10} {1}" -f $f.BaseName, $o.description)
    }
}

# ============================================================ Источник и образ
function Resolve-Source {
    param([string]$InputPath)
    $p = $InputPath.Trim().Trim('"')
    $r = [pscustomobject]@{ Root = $null; Mounted = $false; IsoFile = $null }
    if ($p -match '^[A-Za-z]:?\\?$') {
        $r.Root = $p.Substring(0, 1).ToUpper() + ':\'
        return $r
    }
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "Не найден файл ISO: $p" }
    $r.IsoFile = (Resolve-Path -LiteralPath $p).Path
    Say "Монтирую ISO: $($r.IsoFile)"
    $null = Mount-DiskImage -ImagePath $r.IsoFile -ErrorAction Stop
    $r.Mounted = $true
    $letter = $null
    for ($i = 0; $i -lt 15 -and -not $letter; $i++) {
        Start-Sleep -Milliseconds 700
        $letter = (Get-DiskImage -ImagePath $r.IsoFile | Get-Volume -ErrorAction SilentlyContinue).DriveLetter
    }
    if (-not $letter) { throw 'ISO смонтирован, но буква диска не определилась' }
    $r.Root = ([string]$letter).Substring(0, 1) + ':\'
    return $r
}

function Get-ImageBuild {
    param([string]$Image, [int]$Index)
    try {
        $i = Get-WindowsImage -ImagePath $Image -Index $Index -ErrorAction Stop
        if ($i.Version) { return [int]([version]$i.Version).Build }
    } catch { }
    $o = & dism.exe /Get-ImageInfo "/ImageFile:$Image" "/Index:$Index" 2>&1 | Out-String
    if ($o -match '10\.0\.(\d{4,5})') { return [int]$Matches[1] }
    return 0
}

function Select-Edition {
    param($Images, [string]$Wanted, [bool]$NoPrompt)
    if ($Wanted) {
        if ($Wanted -match '^\d+$') {
            $m = @($Images | Where-Object { $_.ImageIndex -eq [int]$Wanted })
        } else {
            $m = @($Images | Where-Object { $_.ImageName -like "*$Wanted" })
            if ($m.Count -eq 0) { $m = @($Images | Where-Object { $_.ImageName -like "*$Wanted*" }) }
        }
        if ($m.Count -eq 0) { throw "Редакция '$Wanted' не найдена в образе" }
        return [int]$m[0].ImageIndex
    }
    if ($Images.Count -eq 1) { return [int]$Images[0].ImageIndex }
    $def = $Images | Where-Object { $_.ImageName -match 'Windows (10|11) Pro$' } | Select-Object -First 1
    if ($NoPrompt) {
        if ($def) { return [int]$def.ImageIndex }
        throw 'Не удалось выбрать редакцию автоматически, укажи -Edition'
    }
    Write-Host 'Редакции в образе:' -ForegroundColor Cyan
    foreach ($i in $Images) { Write-Host ("  {0}  {1}" -f $i.ImageIndex, $i.ImageName) }
    $defIdx = if ($def) { $def.ImageIndex } else { $Images[0].ImageIndex }
    $ans = Read-Host "Индекс редакции [Enter = $defIdx]"
    if (-not $ans) { return [int]$defIdx }
    return [int]$ans
}

# ============================================================ Твики реестра
function AddLM { param([string]$p, [string]$n, $v, [string]$t = 'REG_DWORD') [void]$script:LM.Add(@($p, $n, $v, $t)) }
function AddLS { param([string]$p, [string]$n, $v, [string]$t = 'REG_DWORD') [void]$script:LS.Add(@($p, $n, $v, $t)) }
function AddLU { param([string]$p, [string]$n, $v, [string]$t = 'REG_DWORD') [void]$script:LU.Add(@($p, $n, $v, $t)) }

function Build-TweakLists {
    param($P, [bool]$IsWin11)
    $script:LM = New-Object System.Collections.ArrayList   # HKLM\SOFTWARE
    $script:LS = New-Object System.Collections.ArrayList   # HKLM\SYSTEM\ControlSet001
    $script:LU = New-Object System.Collections.ArrayList   # HKCU шаблона пользователя (Default)
    $t = $P.tweaks
    $adv = 'Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    $wp  = 'Policies\Microsoft\Windows'

    if ($t.telemetryZero) {
        $dc = "$wp\DataCollection"
        AddLM $dc 'AllowTelemetry' 0
        AddLM $dc 'DoNotShowFeedbackNotifications' 1
        AddLM $dc 'DisableOneSettingsDownloads' 1
        AddLM $dc 'LimitDiagnosticLogCollection' 1
        AddLM $dc 'DisableDiagnosticDataViewer' 1
        AddLM 'Microsoft\Windows\CurrentVersion\Policies\DataCollection' 'AllowTelemetry' 0
        AddLM "$wp\Windows Error Reporting" 'Disabled' 1
        AddLM 'Microsoft\Windows\Windows Error Reporting' 'Disabled' 1
        AddLM "$wp\AppCompat" 'AITEnable' 0
        AddLM "$wp\AppCompat" 'DisableInventory' 1
        AddLM "$wp\AppCompat" 'DisableUAR' 1
        AddLM "$wp\AppCompat" 'DisablePCA' 1
        AddLM 'Policies\Microsoft\SQMClient\Windows' 'CEIPEnable' 0
        AddLM 'Policies\Microsoft\MRT' 'DontReportInfectionInformation' 1
        AddLU 'Software\Microsoft\Siuf\Rules' 'NumberOfSIUFInPeriod' 0
    }

    if ($t.privacy) {
        AddLM "$wp\AdvertisingInfo" 'DisabledByGroupPolicy' 1
        AddLM "$wp\System" 'EnableActivityFeed' 0
        AddLM "$wp\System" 'PublishUserActivities' 0
        AddLM "$wp\System" 'UploadUserActivities' 0
        AddLM "$wp\System" 'AllowCrossDeviceClipboard' 0
        AddLM "$wp\LocationAndSensors" 'DisableLocation' 1
        AddLM 'Policies\Microsoft\FindMyDevice' 'AllowFindMyDevice' 0
        AddLM 'Policies\Microsoft\InputPersonalization' 'AllowInputPersonalization' 0
        AddLM "$wp\SettingSync" 'DisableSettingSync' 2
        AddLM "$wp\SettingSync" 'DisableSettingSyncUserOverride' 1
        AddLM "$wp\CloudContent" 'DisableTailoredExperiencesWithDiagnosticData' 1
        AddLM "$wp\Maps" 'AutoDownloadAndUpdateMapData' 0
        AddLM "$wp\TabletPC" 'PreventHandwritingDataSharing' 1
        AddLM "$wp\HandwritingErrorReports" 'PreventHandwritingErrorReports' 1
        AddLU 'Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo' 'Enabled' 0
        AddLU 'Software\Microsoft\Windows\CurrentVersion\Privacy' 'TailoredExperiencesWithDiagnosticDataEnabled' 0
        AddLU 'Software\Microsoft\InputPersonalization' 'RestrictImplicitInkCollection' 1
        AddLU 'Software\Microsoft\InputPersonalization' 'RestrictImplicitTextCollection' 1
        AddLU 'Software\Microsoft\InputPersonalization\TrainedDataStore' 'HarvestContacts' 0
        AddLU 'Software\Microsoft\Personalization\Settings' 'AcceptedPrivacyPolicy' 0
    }

    if ($t.noAdsAndSuggestions) {
        $cc = "$wp\CloudContent"
        AddLM $cc 'DisableWindowsConsumerFeatures' 1
        AddLM $cc 'DisableWindowsSpotlightFeatures' 1
        AddLM $cc 'DisableCloudOptimizedContent' 1
        AddLM $cc 'DisableSoftLanding' 1
        $cdm = 'Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
        foreach ($n in 'ContentDeliveryAllowed', 'OemPreInstalledAppsEnabled', 'PreInstalledAppsEnabled',
                       'PreInstalledAppsEverEnabled', 'SilentInstalledAppsEnabled', 'SystemPaneSuggestionsEnabled',
                       'FeatureManagementEnabled', 'SoftLandingEnabled', 'RotatingLockScreenEnabled',
                       'RotatingLockScreenOverlayEnabled', 'SubscribedContent-338387Enabled',
                       'SubscribedContent-338388Enabled', 'SubscribedContent-338389Enabled',
                       'SubscribedContent-353694Enabled', 'SubscribedContent-353696Enabled',
                       'SubscribedContent-338393Enabled', 'SubscribedContent-310093Enabled',
                       'SubscribedContent-314563Enabled', 'SubscribedContent-88000326Enabled') {
            AddLU $cdm $n 0
        }
        AddLU $adv 'Start_IrisRecommendations' 0
        AddLU $adv 'Start_AccountNotifications' 0
        AddLU $adv 'ShowSyncProviderNotifications' 0
        AddLU 'Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement' 'ScoobeSystemSettingEnabled' 0
    }

    if ($t.noCopilotRecall) {
        AddLM "$wp\WindowsCopilot" 'TurnOffWindowsCopilot' 1
        AddLM "$wp\WindowsAI" 'DisableAIDataAnalysis' 1
        AddLU 'Software\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 1
    }

    if ($t.noWidgetsChat) {
        AddLM 'Policies\Microsoft\Dsh' 'AllowNewsAndInterests' 0
        AddLM "$wp\Windows Chat" 'ChatIcon' 3
        AddLM "$wp\Windows Feeds" 'EnableFeeds' 0
    }

    if ($t.noGameBar) {
        AddLM "$wp\GameDVR" 'AllowGameDVR' 0
        AddLU 'System\GameConfigStore' 'GameDVR_Enabled' 0
        AddLU 'Software\Microsoft\Windows\CurrentVersion\GameDVR' 'AppCaptureEnabled' 0
        AddLU 'Software\Microsoft\GameBar' 'ShowStartupPanel' 0
        AddLU 'Software\Microsoft\GameBar' 'UseNexusForGameBarEnabled' 0
    }

    if ($t.noWebSearch) {
        $ws = "$wp\Windows Search"
        AddLM $ws 'AllowCortana' 0
        AddLM $ws 'DisableWebSearch' 1
        AddLM $ws 'ConnectedSearchUseWeb' 0
        AddLM $ws 'AllowSearchToUseLocation' 0
        AddLU 'Software\Microsoft\Windows\CurrentVersion\Search' 'BingSearchEnabled' 0
        AddLU 'Software\Policies\Microsoft\Windows\Explorer' 'DisableSearchBoxSuggestions' 1
    }

    if ($t.cleanTaskbar) {
        AddLU 'Software\Microsoft\Windows\CurrentVersion\Search' 'SearchboxTaskbarMode' 0
        AddLU $adv 'ShowTaskViewButton' 0
        if ($IsWin11) {
            AddLU $adv 'TaskbarMn' 0
        } else {
            AddLU "$adv\People" 'PeopleBand' 0
            AddLU 'Software\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'HideSCAMeetNow' 1
            AddLU 'Software\Microsoft\Windows\CurrentVersion\Feeds' 'ShellFeedsTaskbarViewMode' 2
        }
    }

    if ($t.noDeliveryOptimization) { AddLM "$wp\DeliveryOptimization" 'DODownloadMode' 0 }
    if ($t.noDeviceEncryption)     { AddLS 'Control\BitLocker' 'PreventDeviceEncryption' 1 }
    if ($t.freeReservedStorage)    { AddLM 'Microsoft\Windows\CurrentVersion\ReserveManager' 'ShippedWithReserves' 0 }

    if ($t.fastShutdown) {
        AddLS 'Control' 'WaitToKillServiceTimeout' '2000' 'REG_SZ'
        AddLU 'Control Panel\Desktop' 'WaitToKillAppTimeout' '2000' 'REG_SZ'
        AddLU 'Control Panel\Desktop' 'HungAppTimeout' '2000' 'REG_SZ'
        AddLU 'Control Panel\Desktop' 'AutoEndTasks' '1' 'REG_SZ'
    }

    if ($t.fasterStartup) {
        AddLU 'Software\Microsoft\Windows\CurrentVersion\Explorer\Serialize' 'StartupDelayInMSec' 0
        AddLM 'Microsoft\Windows\CurrentVersion\Authentication\LogonUI\BootAnimation' 'DisableStartupSound' 1
    }

    if ($t.showFileExtensions) { AddLU $adv 'HideFileExt' 0 }
    if ($t.showHiddenFiles)    { AddLU $adv 'Hidden' 1 }
    if ($t.explorerThisPC)     { AddLU $adv 'LaunchTo' 1 }
    if ($t.taskbarAlignLeft -and $IsWin11) { AddLU $adv 'TaskbarAl' 0 }

    if ($t.darkMode) {
        AddLU 'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'AppsUseLightTheme' 0
        AddLU 'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'SystemUsesLightTheme' 0
    }

    if ($t.noStickyKeysPrompt) {
        AddLU 'Control Panel\Accessibility\StickyKeys' 'Flags' '506' 'REG_SZ'
        AddLU 'Control Panel\Accessibility\Keyboard Response' 'Flags' '122' 'REG_SZ'
        AddLU 'Control Panel\Accessibility\ToggleKeys' 'Flags' '58' 'REG_SZ'
    }

    if ($t.numLockOn) { AddLU 'Control Panel\Keyboard' 'InitialKeyboardIndicators' '2' 'REG_SZ' }
    if ($t.bypassNro) { AddLM 'Microsoft\Windows\CurrentVersion\OOBE' 'BypassNRO' 1 }

    # --- Windows Update ---
    $u = $t.updates
    if ($u) {
        $wu = "$wp\WindowsUpdate"
        if ($u.mode -eq 'notify') {
            AddLM "$wu\AU" 'NoAutoUpdate' 0
            AddLM "$wu\AU" 'AUOptions' 2
        }
        if ($u.noAutoReboot) { AddLM "$wu\AU" 'NoAutoRebootWithLoggedOnUsers' 1 }
        if ($null -ne $u.activeHoursStart -and $null -ne $u.activeHoursEnd) {
            AddLM $wu 'SetActiveHours' 1
            AddLM $wu 'ActiveHoursStart' ([int]$u.activeHoursStart)
            AddLM $wu 'ActiveHoursEnd' ([int]$u.activeHoursEnd)
        }
        if ($u.excludeDrivers) { AddLM $wu 'ExcludeWUDriversInQualityUpdate' 1 }
        if ($u.deferFeatureDays -gt 0) {
            AddLM $wu 'DeferFeatureUpdates' 1
            AddLM $wu 'DeferFeatureUpdatesPeriodInDays' ([int]$u.deferFeatureDays)
        }
        if ($u.deferQualityDays -gt 0) {
            AddLM $wu 'DeferQualityUpdates' 1
            AddLM $wu 'DeferQualityUpdatesPeriodInDays' ([int]$u.deferQualityDays)
        }
    }

    # --- Defender (остаётся включённым) ---
    $d = $t.defender
    if ($d) {
        $dn = 'Policies\Microsoft\Windows Defender'
        if ($null -ne $d.scanHour) {
            AddLM "$dn\Scan" 'ScheduleDay' 0
            AddLM "$dn\Scan" 'ScheduleTime' ([int]$d.scanHour * 60)
            AddLM "$dn\Scan" 'ScanParameters' 2
            AddLM "$dn\Scan" 'AvgCPULoadFactor' 30
        }
        if ($d.cloud -eq $false) {
            AddLM "$dn\Spynet" 'SpynetReporting' 0
            AddLM "$dn\Spynet" 'SubmitSamplesConsent' 2
        }
    }
}

# ============================================================ autounattend.xml
function New-UnattendXml {
    param([string]$User, [string]$Pass, [string]$Loc, [string]$Tz, [bool]$Bypass)
    $xu = [Security.SecurityElement]::Escape($User)
    $xp = [Security.SecurityElement]::Escape($Pass)
    $ns = 'processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"'

    $pe = ''
    if ($Bypass) {
        $cmds = ''
        $order = 1
        foreach ($n in 'BypassTPMCheck', 'BypassSecureBootCheck', 'BypassRAMCheck', 'BypassCPUCheck', 'BypassStorageCheck') {
            $cmds += "        <RunSynchronousCommand wcm:action=`"add`"><Order>$order</Order><Path>reg add HKLM\SYSTEM\Setup\LabConfig /v $n /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>`r`n"
            $order++
        }
        $pe = @"
  <settings pass="windowsPE">
    <component name="Microsoft-Windows-Setup" $ns>
      <RunSynchronous>
$cmds      </RunSynchronous>
    </component>
  </settings>

"@
    }

    $intl = ''
    if ($Loc) {
        $xl = [Security.SecurityElement]::Escape($Loc)
        $intl = @"
    <component name="Microsoft-Windows-International-Core" $ns>
      <InputLocale>$xl</InputLocale>
      <SystemLocale>$xl</SystemLocale>
      <UserLocale>$xl</UserLocale>
    </component>

"@
    }

    $tzx = ''
    if ($Tz) { $tzx = "      <TimeZone>$([Security.SecurityElement]::Escape($Tz))</TimeZone>`r`n" }

    return @"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend">
$pe  <settings pass="oobeSystem">
$intl    <component name="Microsoft-Windows-Shell-Setup" $ns>
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
        <ProtectYourPC>3</ProtectYourPC>
      </OOBE>
$tzx      <UserAccounts>
        <LocalAccounts>
          <LocalAccount wcm:action="add">
            <Name>$xu</Name>
            <DisplayName>$xu</DisplayName>
            <Group>Administrators</Group>
            <Password><Value>$xp</Value><PlainText>true</PlainText></Password>
          </LocalAccount>
        </LocalAccounts>
      </UserAccounts>
    </component>
  </settings>
</unattend>
"@
}

# ============================================================ Очистка и отчёт
function Invoke-Cleanup {
    Say 'Аварийная очистка...' 'Yellow'
    foreach ($h in 'zSOFTWARE', 'zSYSTEM', 'zNTUSER', 'zBOOT') { $null = Run 'reg.exe' @('unload', "HKLM\$h") }
    $null = & dism.exe /Cleanup-Wim 2>&1
    if (Test-Path $WorkDir) { Remove-Forced $WorkDir }
    Ok 'Готово. Если ISO был смонтирован скриптом, размонтируй его вручную (ПКМ по диску -> Извлечь).'
}

function Write-BuildReport {
    param([string]$Path, [System.Collections.IDictionary]$Info)
    $r = $script:Report
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("# WinForge $($script:Version) - отчёт о сборке")
    [void]$sb.AppendLine('')
    foreach ($k in $Info.Keys) { [void]$sb.AppendLine("- **$k**: $($Info[$k])") }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("## Удалённые приложения ($($r.RemovedApps.Count))")
    foreach ($x in $r.RemovedApps) { [void]$sb.AppendLine("- $x") }
    if ($r.FailedApps.Count -gt 0) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine("## Не удалось удалить ($($r.FailedApps.Count))")
        foreach ($x in $r.FailedApps) { [void]$sb.AppendLine("- $x") }
    }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("## Удалённые компоненты Windows ($($r.Capabilities.Count))")
    foreach ($x in $r.Capabilities) { [void]$sb.AppendLine("- $x") }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("## Отключённые службы ($($r.Services.Count))")
    foreach ($x in $r.Services) { [void]$sb.AppendLine("- $x") }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("## Удалённые задачи планировщика ($($r.Tasks.Count))")
    foreach ($x in $r.Tasks) { [void]$sb.AppendLine("- $x") }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("Применено параметров реестра: $($r.TweakCount), ошибок записи: $($r.RegFail)")
    [IO.File]::WriteAllText($Path, $sb.ToString(), (New-Object Text.UTF8Encoding $true))
}

# ============================================================ ГЛАВНАЯ ЛОГИКА
$clock         = [Diagnostics.Stopwatch]::StartNew()
$src           = $null
$imageMounted  = $false
$bootMounted   = $false
$hives         = @()
$Iso           = Join-Path $WorkDir 'iso'
$Mnt           = Join-Path $WorkDir 'mnt'
$BMnt          = Join-Path $WorkDir 'bootmnt'
$logFile       = Join-Path $env:TEMP ("WinForge_{0}.log" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
Start-Transcript -Path $logFile -Force | Out-Null

try {
    Show-Banner
    if ($ListProfiles) { Show-Profiles; return }
    if ($Cleanup)      { Invoke-Cleanup; return }

    # ---------------- Проверки окружения ----------------
    if ($PSVersionTable.PSEdition -eq 'Core') { throw 'Запусти скрипт в Windows PowerShell 5.1 (powershell.exe), а не в pwsh 7.' }
    if ($WorkDir -match '\s') { throw 'Путь WorkDir не должен содержать пробелов.' }
    $oscdimg = Find-Oscdimg
    if (-not $oscdimg) { throw 'oscdimg.exe не найден. Установи Windows ADK (Deployment Tools) или положи oscdimg.exe рядом со скриптом.' }
    Say "oscdimg: $oscdimg" 'DarkGray'

    # ---------------- Источник ----------------
    if (-not $IsoPath) {
        if ($Unattended) { throw 'В режиме -Unattended нужен параметр -IsoPath' }
        $IsoPath = Read-Host 'Путь к ISO-файлу или буква смонтированного диска (например D:\)'
    }
    $src = Resolve-Source $IsoPath

    if ($VerifyHash) {
        if ($src.IsoFile) {
            Say 'Проверяю SHA256 ISO...'
            $h = (Get-FileHash -LiteralPath $src.IsoFile -Algorithm SHA256).Hash
            if ($h -ne $VerifyHash.Trim().ToUpper()) { throw "SHA256 не совпал! Ожидалось $VerifyHash, получено $h" }
            Ok 'SHA256 совпал'
        } else { Warn '-VerifyHash работает только когда указан файл .iso' }
    }

    $srcImg = @("$($src.Root)sources\install.wim", "$($src.Root)sources\install.esd") | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $srcImg) { throw "В $($src.Root)sources нет install.wim / install.esd" }
    $images = @(Get-WindowsImage -ImagePath $srcImg -ErrorAction Stop)

    if ($ListEditions) {
        Write-Host 'Редакции в образе:' -ForegroundColor Cyan
        foreach ($i in $images) { Write-Host ("  {0}  {1}" -f $i.ImageIndex, $i.ImageName) }
        return
    }

    $idx     = Select-Edition $images $Edition ([bool]$Unattended)
    $imgName = ($images | Where-Object { $_.ImageIndex -eq $idx } | Select-Object -First 1).ImageName
    $build   = Get-ImageBuild $srcImg $idx
    $IsWin11 = if ($build -gt 0) { $build -ge 22000 } else { $imgName -match '11' }
    $osLabel = if ($IsWin11) { 'Windows 11' } else { 'Windows 10' }
    Ok "Образ: $imgName (build $build) -> $osLabel"
    if (-not $IsWin11) { Warn 'Windows 10: поддержка 22H2 закончилась 14.10.2025, без программы ESU обновления безопасности не приходят.' }

    # ---------------- Профиль ----------------
    if (-not $BuildProfile) {
        if ($Unattended) { $BuildProfile = 'extreme' }
        else {
            Show-Profiles
            $BuildProfile = Read-Host 'Профиль [Enter = extreme]'
            if (-not $BuildProfile) { $BuildProfile = 'extreme' }
        }
    }
    $P = Import-BuildProfile $BuildProfile
    Ok "Профиль: $($P.name) - $($P.description)"

    # ---------------- Пользователь, вывод ----------------
    if (-not $UserName) {
        if ($Unattended) { $UserName = 'User' }
        else { $UserName = (Read-Host 'Имя локального пользователя [Enter = User]').Trim(); if (-not $UserName) { $UserName = 'User' } }
    }
    if ($null -eq $Password -and -not $Unattended) { $Password = Read-Host 'Пароль (Enter = без пароля)' }
    if ($null -eq $Password) { $Password = '' }

    if (-not $Output) {
        $stamp = Get-Date -Format 'yyyyMMdd'
        $Output = Join-Path ([Environment]::GetFolderPath('Desktop')) ("WinForge_{0}_{1}_{2}.iso" -f ($osLabel -replace ' ', ''), $P.name, $stamp)
    }
    $useBypass = $IsWin11 -and (-not $NoBypass)

    if (-not $Unattended) {
        Write-Host ''
        Write-Host '--- Параметры сборки ---' -ForegroundColor Cyan
        Write-Host "  Система   : $imgName"
        Write-Host "  Профиль   : $($P.name)"
        Write-Host "  Формат    : $Format"
        Write-Host "  Диск      : $(if ($Hdd) { 'HDD (SysMain остаётся)' } else { 'SSD' })"
        Write-Host "  Обход TPM : $(if ($useBypass) { 'да' } else { 'нет' })"
        Write-Host "  Польз.    : $UserName"
        Write-Host "  Результат : $Output"
        $go = Read-Host 'Начать сборку? [Y/n]'
        if ($go -match '^[nNнН]') { Say 'Отменено.'; return }
    }

    $qual = (Split-Path $WorkDir -Qualifier).TrimEnd(':')
    $free = (Get-PSDrive $qual).Free / 1GB
    if ($free -lt 25) { throw ("Мало места на {0}: свободно {1:N1} ГБ, нужно минимум 25 ГБ" -f $qual, $free) }

    # ---------------- 1. Подготовка и копирование ----------------
    Step 'Копирование файлов ISO'
    $null = & dism.exe /Cleanup-Wim 2>&1
    if (Test-Path $WorkDir) { Remove-Forced $WorkDir }
    New-Item -ItemType Directory -Path $Iso, $Mnt, $BMnt -Force | Out-Null
    $rc = Run 'robocopy.exe' @($src.Root, $Iso, '/E', '/R:1', '/W:1', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
    if ($rc -ge 8) { throw "robocopy код $rc" }
    $null = Run 'attrib.exe' @('-R', "$Iso\*", '/S', '/D')

    # ---------------- 2. Экспорт редакции ----------------
    Step 'Экспорт выбранной редакции в WIM'
    $isoImg = Get-ChildItem "$Iso\sources" -File | Where-Object { $_.Name -in 'install.wim', 'install.esd' } | Select-Object -First 1
    $wim    = "$Iso\sources\install.wim"
    $tmpWim = "$Iso\sources\install_tmp.wim"
    Dism @('/Export-Image', "/SourceImageFile:$($isoImg.FullName)", "/SourceIndex:$idx", "/DestinationImageFile:$tmpWim", '/Compress:max')
    Remove-Item $isoImg.FullName -Force
    Move-Item $tmpWim $wim -Force
    $sizeBefore = (Get-Item $wim).Length

    # ---------------- 3. Монтирование ----------------
    Step 'Монтирование образа'
    Dism @('/Mount-Image', "/ImageFile:$wim", '/Index:1', "/MountDir:$Mnt")
    $imageMounted = $true

    # ---------------- 4. Приложения ----------------
    Step 'Удаление предустановленных приложений'
    $rm = @($P.removeApps) + @($RemoveApps) | Where-Object { $_ }
    $kp = @($P.keepApps) + @($KeepApps) | Where-Object { $_ }
    foreach ($pkg in (Get-AppxProvisionedPackage -Path $Mnt -ErrorAction Stop)) {
        $name = $pkg.DisplayName
        $hit = $false
        foreach ($pat in $rm) { if ($name -like $pat) { $hit = $true; break } }
        if (-not $hit) { continue }
        $keep = $false
        foreach ($pat in $kp) { if ($name -like $pat) { $keep = $true; break } }
        if ($keep) { Say "  = оставляю $name" 'DarkGray'; continue }
        try {
            Remove-AppxProvisionedPackage -Path $Mnt -PackageName $pkg.PackageName -ErrorAction Stop | Out-Null
            Say "  - $name" 'DarkGray'
            [void]$script:Report.RemovedApps.Add($name)
        } catch {
            Warn "  не удалось удалить $name"
            [void]$script:Report.FailedApps.Add($name)
        }
    }

    # ---------------- 5. Компоненты Windows и ResetBase ----------------
    Step 'Компоненты Windows и очистка хранилища'
    $caps = @($P.removeCapabilities) | Where-Object { $_ }
    if ($caps.Count -gt 0) {
        try {
            Say '  читаю список компонентов (может занять пару минут)...' 'DarkGray'
            $installed = @(Get-WindowsCapability -Path $Mnt -ErrorAction Stop | Where-Object { $_.State -eq 'Installed' })
            foreach ($c in $installed) {
                foreach ($prefix in $caps) {
                    if ($c.Name -like "$prefix*") {
                        try {
                            Remove-WindowsCapability -Path $Mnt -Name $c.Name -ErrorAction Stop | Out-Null
                            Say "  - $($c.Name)" 'DarkGray'
                            [void]$script:Report.Capabilities.Add($c.Name)
                        } catch { Warn "  не удалось удалить $($c.Name)" }
                        break
                    }
                }
            }
        } catch { Warn "Не удалось получить список компонентов: $($_.Exception.Message)" }
    }
    if ($IsWin11) { $null = Run 'dism.exe' @("/Image:$Mnt", '/Disable-Feature', '/FeatureName:Recall', '/Remove') }
    if ($P.resetBase -ne $false) {
        Say '  ResetBase (долго, но уменьшает образ)...' 'DarkGray'
        Dism @("/Image:$Mnt", '/Cleanup-Image', '/StartComponentCleanup', '/ResetBase')
    }

    # ---------------- 6. Файлы: Edge / WebView2 / OneDrive ----------------
    Step 'Удаление Edge, WebView2, OneDrive'
    $x86 = "$Mnt\Program Files (x86)\Microsoft"
    $rmEdge = [bool]$P.removeEdge
    $rmWv   = [bool]$P.removeWebView2
    if ($rmEdge) {
        foreach ($d in 'Edge', 'EdgeCore') { Remove-Forced "$x86\$d" }
        Remove-Forced "$Mnt\Windows\SystemApps\Microsoft.MicrosoftEdge_8wekyb3d8bbwe"
        Remove-Forced "$Mnt\Program Files\Microsoft\Edge"
    }
    if ($rmWv) {
        Remove-Forced "$x86\EdgeWebView"
        Remove-Forced "$Mnt\Windows\System32\Microsoft-Edge-WebView"
        Get-ChildItem "$Mnt\Windows\WinSxS" -Directory -Filter '*microsoft-edge-webview*' -ErrorAction SilentlyContinue |
            ForEach-Object { Remove-Forced $_.FullName }
    }
    if ($rmEdge -and $rmWv) { Remove-Forced "$x86\EdgeUpdate" }
    if ($P.removeOneDrive) {
        foreach ($f in "$Mnt\Windows\System32\OneDriveSetup.exe", "$Mnt\Windows\SysWOW64\OneDriveSetup.exe") { Remove-Forced $f }
    }

    # ---------------- 7. Реестр, службы, задачи ----------------
    Step 'Настройка реестра, служб и задач планировщика'
    $cfg = "$Mnt\Windows\System32\config"
    Load-Hive 'zSOFTWARE' "$cfg\SOFTWARE";                 $hives += 'zSOFTWARE'
    Load-Hive 'zSYSTEM'   "$cfg\SYSTEM";                   $hives += 'zSYSTEM'
    Load-Hive 'zNTUSER'   "$Mnt\Users\Default\NTUSER.DAT"; $hives += 'zNTUSER'

    Build-TweakLists $P $IsWin11
    foreach ($r in $script:LM) { Reg-Set "HKLM\zSOFTWARE\$($r[0])"            $r[1] $r[2] $r[3] }
    foreach ($r in $script:LS) { Reg-Set "HKLM\zSYSTEM\ControlSet001\$($r[0])" $r[1] $r[2] $r[3] }
    foreach ($r in $script:LU) { Reg-Set "HKLM\zNTUSER\$($r[0])"              $r[1] $r[2] $r[3] }
    $script:Report.TweakCount = $script:LM.Count + $script:LS.Count + $script:LU.Count

    if ($P.removeOneDrive) { Reg-DelVal 'HKLM\zNTUSER\Software\Microsoft\Windows\CurrentVersion\Run' 'OneDriveSetup' }

    # Службы: отключаем только реально существующие (иначе в реестре появляются пустые ключи служб)
    $svcList = @($P.disableServices)
    if (-not $Hdd) { $svcList += @($P.disableServicesSsd) }
    foreach ($svc in ($svcList | Where-Object { $_ })) {
        $k = "HKLM\zSYSTEM\ControlSet001\Services\$svc"
        if (Reg-Exists $k) { Reg-Set $k 'Start' 4; [void]$script:Report.Services.Add($svc) }
    }
    $edgeSvc = @()
    if ($rmEdge)            { $edgeSvc += 'MicrosoftEdgeElevationService' }
    if ($rmEdge -and $rmWv) { $edgeSvc += 'edgeupdate', 'edgeupdatem' }
    foreach ($svc in $edgeSvc) { Reg-Del "HKLM\zSYSTEM\ControlSet001\Services\$svc" }

    # Задачи планировщика: файлы + записи в TaskCache
    $tasksRoot = "$Mnt\Windows\System32\Tasks"
    $treeRoot  = 'HKLM\zSOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tree'
    foreach ($tf in (@($P.removeTaskFolders) | Where-Object { $_ })) {
        if (Test-Path "$tasksRoot\Microsoft\Windows\$tf") {
            Remove-Forced "$tasksRoot\Microsoft\Windows\$tf"
            Reg-Del "$treeRoot\Microsoft\Windows\$tf"
            [void]$script:Report.Tasks.Add("Microsoft\Windows\$tf")
        }
    }
    $rootPatterns = @()
    if ($rmEdge -and $rmWv)    { $rootPatterns += 'MicrosoftEdgeUpdate*' }
    if ($P.removeOneDrive)     { $rootPatterns += 'OneDrive*' }
    if ($rootPatterns.Count -gt 0) {
        Get-ChildItem $tasksRoot -File -ErrorAction SilentlyContinue | ForEach-Object {
            $fn = $_.Name
            foreach ($pat in $rootPatterns) {
                if ($fn -like $pat) {
                    Remove-Forced $_.FullName
                    Reg-Del "$treeRoot\$fn"
                    [void]$script:Report.Tasks.Add($fn)
                    break
                }
            }
        }
    }

    # Следы Edge в реестре. Политики EdgeUpdate/WebView2 НЕ создаём - установка WebView2 приложениями не блокируется.
    $sw = 'HKLM\zSOFTWARE'
    if ($rmEdge) {
        foreach ($k in 'Microsoft\Edge', 'WOW6432Node\Microsoft\Edge',
                       'Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge',
                       'WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge') { Reg-Del "$sw\$k" }
    }
    if ($rmWv) {
        foreach ($k in 'WOW6432Node\Microsoft\EdgeWebView',
                       'WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft EdgeWebView') { Reg-Del "$sw\$k" }
    }
    if ($rmEdge -and $rmWv) {
        foreach ($k in 'Microsoft\EdgeUpdate', 'WOW6432Node\Microsoft\EdgeUpdate',
                       'Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge Update',
                       'WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge Update') { Reg-Del "$sw\$k" }
    }

    foreach ($h in $hives) { Unload-Hive $h }
    $hives = @()

    # ---------------- 8. Сохранение образа ----------------
    Step 'Сохранение изменений install.wim'
    Dism @('/Unmount-Image', "/MountDir:$Mnt", '/Commit')
    $imageMounted = $false

    # ---------------- 9. Упаковка ----------------
    Step "Финальная упаковка install.$Format"
    if ($Format -eq 'esd') {
        Dism @('/Export-Image', "/SourceImageFile:$wim", '/SourceIndex:1', "/DestinationImageFile:$Iso\sources\install.esd", '/Compress:recovery')
        Remove-Item $wim -Force
        $finalImg = "$Iso\sources\install.esd"
    } else {
        $tmpFinal = "$Iso\sources\install_final.tmp"
        Dism @('/Export-Image', "/SourceImageFile:$wim", '/SourceIndex:1', "/DestinationImageFile:$tmpFinal", '/Compress:max')
        Remove-Item $wim -Force
        Move-Item $tmpFinal $wim -Force
        $finalImg = $wim
    }
    $sizeAfter = (Get-Item $finalImg).Length

    # ---------------- 10. boot.wim: обход проверок (только Win11) ----------------
    Step 'Патч boot.wim (обход TPM/RAM/Secure Boot)'
    if ($useBypass) {
        Dism @('/Mount-Image', "/ImageFile:$Iso\sources\boot.wim", '/Index:2', "/MountDir:$BMnt")
        $bootMounted = $true
        Load-Hive 'zBOOT' "$BMnt\Windows\System32\config\SYSTEM"; $hives += 'zBOOT'
        foreach ($n in 'BypassTPMCheck', 'BypassSecureBootCheck', 'BypassRAMCheck', 'BypassCPUCheck', 'BypassStorageCheck') {
            Reg-Set 'HKLM\zBOOT\Setup\LabConfig' $n 1
        }
        Reg-Set 'HKLM\zBOOT\Setup\MoSetup' 'AllowUpgradesWithUnsupportedTPMOrCPU' 1
        foreach ($h in $hives) { Unload-Hive $h }
        $hives = @()
        Dism @('/Unmount-Image', "/MountDir:$BMnt", '/Commit')
        $bootMounted = $false
        $appr = "$Iso\sources\appraiserres.dll"
        if (Test-Path $appr) { Set-Content -Path $appr -Value '' -Encoding Ascii -Force }
    } else { Say '  пропуск (Windows 10 или указан -NoBypass)' 'DarkGray' }

    # ---------------- 11. autounattend.xml ----------------
    Step 'Создание autounattend.xml'
    $xml = New-UnattendXml -User $UserName -Pass $Password -Loc $Locale -Tz $TimeZone -Bypass $useBypass
    [IO.File]::WriteAllText("$Iso\autounattend.xml", $xml, (New-Object Text.UTF8Encoding $false))

    # ---------------- 12. Сборка ISO ----------------
    Step 'Сборка ISO через oscdimg'
    $etfs = "$Iso\boot\etfsboot.com"
    $efi  = "$Iso\efi\microsoft\boot\efisys_noprompt.bin"
    if (-not (Test-Path $efi)) { $efi = "$Iso\efi\microsoft\boot\efisys.bin" }
    if (-not (Test-Path $etfs) -or -not (Test-Path $efi)) { throw 'Не найдены загрузочные файлы etfsboot.com / efisys.bin' }

    # Собираем в ASCII-путь внутри рабочей папки, потом переносим (oscdimg капризен к кириллице в пути)
    $tmpIso = Join-Path $WorkDir 'out.iso'
    $oscOut = Join-Path $WorkDir 'oscdimg.out.txt'
    $oscErr = Join-Path $WorkDir 'oscdimg.err.txt'
    $oscArgs = "-m -o -u2 -udfver102 -lWINFORGE -bootdata:2#p0,e,b`"$etfs`"#pEF,e,b`"$efi`" `"$Iso`" `"$tmpIso`""
    $proc = Start-Process -FilePath $oscdimg -ArgumentList $oscArgs -Wait -NoNewWindow -PassThru -RedirectStandardOutput $oscOut -RedirectStandardError $oscErr
    if ($proc.ExitCode -ne 0) {
        Get-Content $oscOut, $oscErr -ErrorAction SilentlyContinue | Write-Host
        $KeepWorkDir = [switch]$true
        throw "oscdimg завершился с кодом $($proc.ExitCode). Рабочая папка сохранена: $WorkDir"
    }
    $outDir = Split-Path $Output -Parent
    if ($outDir -and -not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
    if (Test-Path $Output) { Remove-Item $Output -Force }
    Move-Item $tmpIso $Output -Force

    # ---------------- 13. Хэш и отчёт ----------------
    Step 'SHA256 и отчёт о сборке'
    $hash = (Get-FileHash -LiteralPath $Output -Algorithm SHA256).Hash
    Set-Content -Path "$Output.sha256" -Value ("{0} *{1}" -f $hash, (Split-Path $Output -Leaf)) -Encoding Ascii
    $info = [ordered]@{
        'Система'          = $imgName
        'Профиль'          = $P.name
        'Формат образа'    = $Format
        'Размер образа до' = ('{0:N2} ГБ' -f ($sizeBefore / 1GB))
        'Размер образа после' = ('{0:N2} ГБ' -f ($sizeAfter / 1GB))
        'Размер ISO'       = ('{0:N2} ГБ' -f ((Get-Item $Output).Length / 1GB))
        'SHA256'           = $hash
        'Время сборки'     = $clock.Elapsed.ToString('hh\:mm\:ss')
    }
    Write-BuildReport -Path "$Output.report.md" -Info $info

    Write-Progress -Activity "WinForge $($script:Version)" -Completed
    Write-Host ''
    Ok  "ГОТОВО: $Output"
    Say ("ISO {0:N2} ГБ, образ {1:N2} -> {2:N2} ГБ, время {3}" -f ((Get-Item $Output).Length / 1GB), ($sizeBefore / 1GB), ($sizeAfter / 1GB), $clock.Elapsed.ToString('hh\:mm\:ss')) 'Green'
    Say "SHA256: $hash" 'DarkGray'
    Say "Отчёт: $Output.report.md" 'DarkGray'

    if (-not $KeepWorkDir) { Say 'Удаляю рабочую папку...' 'DarkGray'; Remove-Forced $WorkDir }
}
catch {
    Say "ОШИБКА: $($_.Exception.Message)" 'Red'
    Say 'Совет: запусти с ключом -Cleanup, если остались смонтированные образы.' 'Yellow'
}
finally {
    foreach ($h in $hives) { Unload-Hive $h }
    if ($bootMounted)  { $null = Run 'dism.exe' @('/Unmount-Image', "/MountDir:$BMnt", '/Discard') }
    if ($imageMounted) { $null = Run 'dism.exe' @('/Unmount-Image', "/MountDir:$Mnt",  '/Discard') }
    if ($src -and $src.Mounted -and $src.IsoFile) { $null = Dismount-DiskImage -ImagePath $src.IsoFile -ErrorAction SilentlyContinue }
    Write-Progress -Activity "WinForge $($script:Version)" -Completed
    Stop-Transcript | Out-Null
    Write-Host "Лог: $logFile" -ForegroundColor DarkGray
}
