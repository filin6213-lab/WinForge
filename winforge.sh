#!/usr/bin/env bash
# =============================================================================
#  WinForge for Linux - конструктор облегчённых/приватных образов Windows 10 Pro / 11
#  из официального ISO Microsoft. Использует те же профили (profiles/*.json), что и WinForge.ps1.
#
#  Пример:   sudo ./winforge.sh /путь/до/Win11.iso
#            sudo ./winforge.sh Win11.iso -p balanced -e Pro -u admin --yes
#
#  ЭКСПЕРИМЕНТАЛЬНО: на Linux нет DISM, поэтому нет ResetBase и удаления компонентов Windows
#  (IE, WordPad и т. д.), а приложения удаляются «вручную» (файлы + реестр). Обязательно проверь
#  результат в виртуальной машине.
# =============================================================================
set -o pipefail

VERSION="1.0.0"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROFILES_DIR="$ROOT/profiles"
START_DIR="$(pwd)"
ORIG_ARGS=("$@")

# ----------------------------------------------------------------- значения по умолчанию
ISO_IN=""; PROFILE=""; EDITION=""; OUT=""; WORKDIR="/var/tmp/winforge"; FORMAT="esd"
USER_NAME=""; PASSWORD=""; HAVE_PASSWORD=0; LOCALE=""; TZ_NAME=""; VERIFY=""
KEEP_APPS=(); REMOVE_APPS=()
HDD=0; NO_BYPASS=0; KEEP_WORK=0; UNATTENDED=0
LIST_ED=0; LIST_PROF=0; DO_CLEAN=0; DEPS_ONLY=0

# ----------------------------------------------------------------- вывод
if [[ -t 1 ]]; then
  C_RST=$'\e[0m'; C_RED=$'\e[31m'; C_GRN=$'\e[32m'; C_YEL=$'\e[33m'; C_CYN=$'\e[36m'; C_DIM=$'\e[90m'
else
  C_RST=""; C_RED=""; C_GRN=""; C_YEL=""; C_CYN=""; C_DIM=""
fi
ts()   { date +%H:%M:%S; }
say()  { printf '[%s] %s\n' "$(ts)" "$*"; }
dim()  { printf '%s[%s] %s%s\n' "$C_DIM" "$(ts)" "$*" "$C_RST"; }
ok()   { printf '%s[%s] %s%s\n' "$C_GRN" "$(ts)" "$*" "$C_RST"; }
warn() { printf '%s[%s] %s%s\n' "$C_YEL" "$(ts)" "$*" "$C_RST"; }
die()  { printf '%sОШИБКА: %s%s\n' "$C_RED" "$*" "$C_RST" >&2; exit 1; }
STEP_NO=0; STEP_TOTAL=13
step() { STEP_NO=$((STEP_NO+1)); printf '%s[%s] [%d/%d] %s%s\n' "$C_CYN" "$(ts)" "$STEP_NO" "$STEP_TOTAL" "$*" "$C_RST"; }

usage() {
cat <<EOF
WinForge $VERSION (Linux) - Windows 10 Pro / 11 image builder

Использование:
  sudo $0 /путь/до/образа.iso [параметры]

Параметры:
  -p, --profile NAME|FILE   профиль из profiles/ или путь к .json (по умолчанию extreme)
  -e, --edition IDX|TEXT    индекс или часть названия редакции (по умолчанию Pro)
  -o, --output FILE         куда сохранить ISO (по умолчанию текущая папка)
  -w, --workdir DIR         рабочая папка (по умолчанию $WORKDIR), нужно ~25 ГБ
  -f, --format esd|wim      esd = solid LZMS (меньше), wim = LZX (по умолчанию esd)
  -u, --user NAME           локальный пользователь в autounattend.xml
      --password PASS       пароль (по умолчанию пустой)
      --locale ru-RU        регион/раскладка в OOBE
      --timezone "Russian Standard Time"
      --verify-hash SHA256  проверить SHA256 исходного ISO
      --keep-app PATTERN    не удалять приложения по шаблону (можно несколько раз)
      --remove-app PATTERN  дополнительно удалить приложения по шаблону
      --hdd                 целевой диск HDD: оставить SysMain
      --no-bypass           не добавлять обход TPM/RAM/Secure Boot
      --keep-workdir        не удалять рабочую папку после сборки
  -y, --yes                 без вопросов
      --list-editions       показать редакции в ISO и выйти
      --list-profiles       показать профили и выйти
      --install-deps        только установить зависимости и выйти
      --cleanup             аварийная очистка (размонтировать образы, удалить рабочую папку)
  -h, --help                эта справка
EOF
}

# ----------------------------------------------------------------- разбор аргументов
while (( $# )); do
  case "$1" in
    -p|--profile)      PROFILE="${2:?нужен аргумент для $1}"; shift 2;;
    -e|--edition)      EDITION="${2:?нужен аргумент для $1}"; shift 2;;
    -o|--output)       OUT="${2:?нужен аргумент для $1}"; shift 2;;
    -w|--workdir)      WORKDIR="${2:?нужен аргумент для $1}"; shift 2;;
    -f|--format)       FORMAT="${2:?нужен аргумент для $1}"; shift 2;;
    -u|--user)         USER_NAME="${2:?нужен аргумент для $1}"; shift 2;;
    --password)        PASSWORD="${2-}"; HAVE_PASSWORD=1; shift 2;;
    --locale)          LOCALE="${2:?нужен аргумент для $1}"; shift 2;;
    --timezone)        TZ_NAME="${2:?нужен аргумент для $1}"; shift 2;;
    --verify-hash)     VERIFY="${2:?нужен аргумент для $1}"; shift 2;;
    --keep-app)        KEEP_APPS+=("${2:?нужен аргумент для $1}"); shift 2;;
    --remove-app)      REMOVE_APPS+=("${2:?нужен аргумент для $1}"); shift 2;;
    --hdd)             HDD=1; shift;;
    --no-bypass)       NO_BYPASS=1; shift;;
    --keep-workdir)    KEEP_WORK=1; shift;;
    -y|--yes)          UNATTENDED=1; shift;;
    --list-editions)   LIST_ED=1; shift;;
    --list-profiles)   LIST_PROF=1; shift;;
    --install-deps)    DEPS_ONLY=1; shift;;
    --cleanup)         DO_CLEAN=1; shift;;
    -h|--help)         usage; exit 0;;
    -*)                die "Неизвестный параметр: $1 (см. --help)";;
    *)                 ISO_IN="$1"; shift;;
  esac
done
[[ "$FORMAT" == esd || "$FORMAT" == wim ]] || die "--format должен быть esd или wim"

# ----------------------------------------------------------------- root
if [[ $EUID -ne 0 ]]; then
  if command -v sudo >/dev/null 2>&1; then
    exec sudo -E "$0" "${ORIG_ARGS[@]}"
  fi
  die "Нужны права root (монтирование образа через FUSE). Запусти: sudo $0 ..."
fi

ISO_DIR="$WORKDIR/iso"; MNT="$WORKDIR/mnt"; BMNT="$WORKDIR/bootmnt"; REGDIR="$WORKDIR/reg"
IMG_MOUNTED=0; BOOT_MOUNTED=0; SUCCESS=0
export WIMLIB_IMAGEX_IGNORE_CASE=1

on_exit() {
  local rc=$?
  if (( BOOT_MOUNTED )); then wimlib-imagex unmount "$BMNT" --discard >/dev/null 2>&1; fi
  if (( IMG_MOUNTED ));  then wimlib-imagex unmount "$MNT"  --discard >/dev/null 2>&1; fi
  if (( SUCCESS && ! KEEP_WORK )); then rm -rf -- "$WORKDIR"; fi
  return $rc
}
trap on_exit EXIT
trap 'exit 130' INT TERM

# ----------------------------------------------------------------- зависимости
SEVENZ=""
find_7z() { local c; for c in 7z 7zz 7za; do if command -v "$c" >/dev/null 2>&1; then SEVENZ="$c"; return 0; fi; done; return 1; }

missing_deps() {
  local m=() c
  for c in wimlib-imagex hivexsh hivexregedit xorriso jq sha256sum awk; do
    command -v "$c" >/dev/null 2>&1 || m+=("$c")
  done
  find_7z || m+=("7z")
  if (( ${#m[@]} )); then printf '%s\n' "${m[@]}"; fi
}

install_deps() {
  if command -v apt-get >/dev/null 2>&1; then
    say "apt: устанавливаю зависимости..."
    apt-get update -qq && apt-get install -y wimtools libhivex-bin libwin-hivex-perl xorriso jq p7zip-full
  elif command -v dnf >/dev/null 2>&1; then
    say "dnf: устанавливаю зависимости..."
    dnf install -y wimlib-utils hivex perl-hivex xorriso jq p7zip p7zip-plugins
  elif command -v pacman >/dev/null 2>&1; then
    say "pacman: устанавливаю зависимости..."
    pacman -S --needed --noconfirm wimlib hivex libisoburn jq p7zip
  else
    die "Не удалось определить пакетный менеджер (поддерживаются apt, dnf, pacman). Нужны команды: wimlib-imagex hivexsh hivexregedit xorriso jq 7z"
  fi
}

ensure_deps() {
  local miss a
  mapfile -t miss < <(missing_deps)
  (( ${#miss[@]} )) || return 0
  warn "Не хватает программ: ${miss[*]}"
  if (( ! UNATTENDED )); then
    read -r -p "Установить зависимости через пакетный менеджер? [Y/n] " a
    [[ "$a" =~ ^[nNнН] ]] && die "Без зависимостей продолжить нельзя."
  fi
  install_deps || die "Установка зависимостей не удалась."
  mapfile -t miss < <(missing_deps)
  (( ${#miss[@]} )) && die "После установки всё ещё не хватает: ${miss[*]}. Поставь вручную."
  find_7z
  return 0
}

# ----------------------------------------------------------------- аварийная очистка
if (( DO_CLEAN )); then
  say "Аварийная очистка..."
  command -v wimlib-imagex >/dev/null 2>&1 && {
    wimlib-imagex unmount "$MNT"  --discard >/dev/null 2>&1
    wimlib-imagex unmount "$BMNT" --discard >/dev/null 2>&1
  }
  for m in "$MNT" "$BMNT"; do fusermount -uz "$m" >/dev/null 2>&1 || umount -l "$m" >/dev/null 2>&1; done
  rm -rf -- "$WORKDIR"
  ok "Готово."
  exit 0
fi

# ----------------------------------------------------------------- профили (jq)
load_profile() {
  local ref="$1" depth="${2:-0}" file self ext parent base
  (( depth > 5 )) && { echo "слишком глубокий extends" >&2; return 1; }
  if [[ -f "$ref" ]]; then file="$ref"; else file="$PROFILES_DIR/$ref.json"; fi
  [[ -f "$file" ]] || { echo "Профиль не найден: $ref" >&2; return 1; }
  self="$(jq -c . "$file")" || { echo "Ошибка JSON в $file" >&2; return 1; }
  ext="$(jq -r '.extends // empty' <<<"$self")"
  if [[ -n "$ext" ]]; then
    parent="$(dirname "$file")/$ext.json"
    [[ -f "$parent" ]] || parent="$ext"
    base="$(load_profile "$parent" $((depth+1)))" || return 1
    jq -c -n --argjson a "$base" --argjson b "$self" '$a * ($b | del(.extends))'
  else
    printf '%s\n' "$self"
  fi
}

show_profiles() {
  local f
  printf '%sДоступные профили:%s\n' "$C_CYN" "$C_RST"
  for f in "$PROFILES_DIR"/*.json; do
    [[ -f "$f" ]] || continue
    printf '  %-10s %s\n' "$(basename "$f" .json)" "$(jq -r '.description // ""' "$f")"
  done
}

if (( LIST_PROF )); then show_profiles; exit 0; fi

pj()  { jq -r "$1" <<<"$PROFILE_JSON"; }                       # произвольное выражение
tw()  { [[ "$(jq -r --arg k "$1" '.tweaks[$k] // false' <<<"$PROFILE_JSON")" == "true" ]]; }   # твик включён?
flag(){ [[ "$(jq -r --arg k "$1" '.[$k] // false' <<<"$PROFILE_JSON")" == "true" ]]; }          # флаг профиля
upd() { jq -r --arg k "$1" '.tweaks.updates[$k] // empty' <<<"$PROFILE_JSON"; }

# ----------------------------------------------------------------- генерация .reg
LM=(); LS=(); LU=(); DELM=(); DELS=()
lm() { LM+=("$1|$2|${4:-dword}|$3"); }     # HKLM\SOFTWARE
lsy(){ LS+=("$1|$2|${4:-dword}|$3"); }     # HKLM\SYSTEM\ControlSet001
lu() { LU+=("$1|$2|${4:-dword}|$3"); }     # профиль пользователя по умолчанию

# emit_reg ИМЯ_МАССИВА ПРЕФИКС ФАЙЛ [ПОДПУТЬ]
emit_reg() {
  local arrname="$1" prefix="$2" file="$3" sub="${4:-}"
  local -n arr="$arrname"
  {
    printf 'Windows Registry Editor Version 5.00\n'
    if (( ${#arr[@]} )); then
      printf '%s\n' "${arr[@]}" | LC_ALL=C sort -t'|' -s -k1,1 | awk -F'|' -v prefix="$prefix" -v subp="$sub" '
        BEGIN { last = "" }
        {
          path = $1; name = $2; type = $3; val = $4
          if (path != last) {
            if (subp != "") printf "\n[%s\\%s\\%s]\n", prefix, subp, path
            else            printf "\n[%s\\%s]\n", prefix, path
            last = path
          }
          if (name == "") next
          if (name == "(default)") n = "@"; else n = "\"" name "\""
          if (type == "dword") printf "%s=dword:%08x\n", n, val + 0
          else                 printf "%s=\"%s\"\n", n, val
        }'
    fi
  } > "$file"
}

# emit_del ИМЯ_МАССИВА ПРЕФИКС ФАЙЛ [ПОДПУТЬ]
emit_del() {
  local arrname="$1" prefix="$2" file="$3" sub="${4:-}" p
  local -n arr="$arrname"
  {
    printf 'Windows Registry Editor Version 5.00\n'
    for p in "${arr[@]}"; do
      if [[ -n "$sub" ]]; then printf '\n[-%s\\%s\\%s]\n' "$prefix" "$sub" "$p"
      else                      printf '\n[-%s\\%s]\n' "$prefix" "$p"; fi
    done
  } > "$file"
}

reg_merge() {   # hive prefix file
  local out
  if ! out="$(hivexregedit --merge --prefix "$2" "$1" "$3" 2>&1)"; then
    warn "hivexregedit ($(basename "$3")): ${out:0:300}"
    return 1
  fi
  return 0
}

hive_children() {   # hive path -> имена дочерних ключей (по одному в строке)
  printf 'cd %s\nls\n' "$2" | hivexsh "$1" 2>/dev/null
}

# ----------------------------------------------------------------- твики (порт из WinForge.ps1)
build_tweaks() {
  local wp='Policies\Microsoft\Windows'
  local adv='Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
  local n dc cc ws cdm wu dn

  if tw telemetryZero; then
    dc="$wp\\DataCollection"
    lm "$dc" AllowTelemetry 0
    lm "$dc" DoNotShowFeedbackNotifications 1
    lm "$dc" DisableOneSettingsDownloads 1
    lm "$dc" LimitDiagnosticLogCollection 1
    lm "$dc" DisableDiagnosticDataViewer 1
    lm 'Microsoft\Windows\CurrentVersion\Policies\DataCollection' AllowTelemetry 0
    lm "$wp\\Windows Error Reporting" Disabled 1
    lm 'Microsoft\Windows\Windows Error Reporting' Disabled 1
    lm "$wp\\AppCompat" AITEnable 0
    lm "$wp\\AppCompat" DisableInventory 1
    lm "$wp\\AppCompat" DisableUAR 1
    lm "$wp\\AppCompat" DisablePCA 1
    lm 'Policies\Microsoft\SQMClient\Windows' CEIPEnable 0
    lm 'Policies\Microsoft\MRT' DontReportInfectionInformation 1
    lu 'Software\Microsoft\Siuf\Rules' NumberOfSIUFInPeriod 0
  fi

  if tw privacy; then
    lm "$wp\\AdvertisingInfo" DisabledByGroupPolicy 1
    lm "$wp\\System" EnableActivityFeed 0
    lm "$wp\\System" PublishUserActivities 0
    lm "$wp\\System" UploadUserActivities 0
    lm "$wp\\System" AllowCrossDeviceClipboard 0
    lm "$wp\\LocationAndSensors" DisableLocation 1
    lm 'Policies\Microsoft\FindMyDevice' AllowFindMyDevice 0
    lm 'Policies\Microsoft\InputPersonalization' AllowInputPersonalization 0
    lm "$wp\\SettingSync" DisableSettingSync 2
    lm "$wp\\SettingSync" DisableSettingSyncUserOverride 1
    lm "$wp\\CloudContent" DisableTailoredExperiencesWithDiagnosticData 1
    lm "$wp\\Maps" AutoDownloadAndUpdateMapData 0
    lm "$wp\\TabletPC" PreventHandwritingDataSharing 1
    lm "$wp\\HandwritingErrorReports" PreventHandwritingErrorReports 1
    lu 'Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo' Enabled 0
    lu 'Software\Microsoft\Windows\CurrentVersion\Privacy' TailoredExperiencesWithDiagnosticDataEnabled 0
    lu 'Software\Microsoft\InputPersonalization' RestrictImplicitInkCollection 1
    lu 'Software\Microsoft\InputPersonalization' RestrictImplicitTextCollection 1
    lu 'Software\Microsoft\InputPersonalization\TrainedDataStore' HarvestContacts 0
    lu 'Software\Microsoft\Personalization\Settings' AcceptedPrivacyPolicy 0
  fi

  if tw noAdsAndSuggestions; then
    cc="$wp\\CloudContent"
    lm "$cc" DisableWindowsConsumerFeatures 1
    lm "$cc" DisableWindowsSpotlightFeatures 1
    lm "$cc" DisableCloudOptimizedContent 1
    lm "$cc" DisableSoftLanding 1
    cdm='Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
    for n in ContentDeliveryAllowed OemPreInstalledAppsEnabled PreInstalledAppsEnabled \
             PreInstalledAppsEverEnabled SilentInstalledAppsEnabled SystemPaneSuggestionsEnabled \
             FeatureManagementEnabled SoftLandingEnabled RotatingLockScreenEnabled \
             RotatingLockScreenOverlayEnabled SubscribedContent-338387Enabled \
             SubscribedContent-338388Enabled SubscribedContent-338389Enabled \
             SubscribedContent-353694Enabled SubscribedContent-353696Enabled \
             SubscribedContent-338393Enabled SubscribedContent-310093Enabled \
             SubscribedContent-314563Enabled SubscribedContent-88000326Enabled; do
      lu "$cdm" "$n" 0
    done
    lu "$adv" Start_IrisRecommendations 0
    lu "$adv" Start_AccountNotifications 0
    lu "$adv" ShowSyncProviderNotifications 0
    lu 'Software\Microsoft\Windows\CurrentVersion\UserProfileEngagement' ScoobeSystemSettingEnabled 0
  fi

  if tw noCopilotRecall; then
    lm "$wp\\WindowsCopilot" TurnOffWindowsCopilot 1
    lm "$wp\\WindowsAI" DisableAIDataAnalysis 1
    lu 'Software\Policies\Microsoft\Windows\WindowsCopilot' TurnOffWindowsCopilot 1
  fi

  if tw noWidgetsChat; then
    lm 'Policies\Microsoft\Dsh' AllowNewsAndInterests 0
    lm "$wp\\Windows Chat" ChatIcon 3
    lm "$wp\\Windows Feeds" EnableFeeds 0
  fi

  if tw noGameBar; then
    lm "$wp\\GameDVR" AllowGameDVR 0
    lu 'System\GameConfigStore' GameDVR_Enabled 0
    lu 'Software\Microsoft\Windows\CurrentVersion\GameDVR' AppCaptureEnabled 0
    lu 'Software\Microsoft\GameBar' ShowStartupPanel 0
    lu 'Software\Microsoft\GameBar' UseNexusForGameBarEnabled 0
  fi

  if tw noWebSearch; then
    ws="$wp\\Windows Search"
    lm "$ws" AllowCortana 0
    lm "$ws" DisableWebSearch 1
    lm "$ws" ConnectedSearchUseWeb 0
    lm "$ws" AllowSearchToUseLocation 0
    lu 'Software\Microsoft\Windows\CurrentVersion\Search' BingSearchEnabled 0
    lu 'Software\Policies\Microsoft\Windows\Explorer' DisableSearchBoxSuggestions 1
  fi

  if tw cleanTaskbar; then
    lu 'Software\Microsoft\Windows\CurrentVersion\Search' SearchboxTaskbarMode 0
    lu "$adv" ShowTaskViewButton 0
    if (( IS11 )); then
      lu "$adv" TaskbarMn 0
    else
      lu "$adv\\People" PeopleBand 0
      lu 'Software\Microsoft\Windows\CurrentVersion\Policies\Explorer' HideSCAMeetNow 1
      lu 'Software\Microsoft\Windows\CurrentVersion\Feeds' ShellFeedsTaskbarViewMode 2
    fi
  fi

  tw noDeliveryOptimization && lm "$wp\\DeliveryOptimization" DODownloadMode 0
  tw noDeviceEncryption     && lsy 'Control\BitLocker' PreventDeviceEncryption 1
  tw freeReservedStorage    && lm 'Microsoft\Windows\CurrentVersion\ReserveManager' ShippedWithReserves 0

  if tw fastShutdown; then
    lsy 'Control' WaitToKillServiceTimeout 2000 sz
    lu 'Control Panel\Desktop' WaitToKillAppTimeout 2000 sz
    lu 'Control Panel\Desktop' HungAppTimeout 2000 sz
    lu 'Control Panel\Desktop' AutoEndTasks 1 sz
  fi

  if tw fasterStartup; then
    lu 'Software\Microsoft\Windows\CurrentVersion\Explorer\Serialize' StartupDelayInMSec 0
    lm 'Microsoft\Windows\CurrentVersion\Authentication\LogonUI\BootAnimation' DisableStartupSound 1
  fi

  tw showFileExtensions && lu "$adv" HideFileExt 0
  tw showHiddenFiles    && lu "$adv" Hidden 1
  tw explorerThisPC     && lu "$adv" LaunchTo 1
  if tw taskbarAlignLeft && (( IS11 )); then lu "$adv" TaskbarAl 0; fi

  if tw darkMode; then
    lu 'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' AppsUseLightTheme 0
    lu 'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' SystemUsesLightTheme 0
  fi

  if tw noStickyKeysPrompt; then
    lu 'Control Panel\Accessibility\StickyKeys' Flags 506 sz
    lu 'Control Panel\Accessibility\Keyboard Response' Flags 122 sz
    lu 'Control Panel\Accessibility\ToggleKeys' Flags 58 sz
  fi

  tw numLockOn && lu 'Control Panel\Keyboard' InitialKeyboardIndicators 2 sz
  tw bypassNro && lm 'Microsoft\Windows\CurrentVersion\OOBE' BypassNRO 1

  # --- Windows Update ---
  wu="$wp\\WindowsUpdate"
  if [[ "$(pj '.tweaks.updates // empty | type')" == "object" ]]; then
    if [[ "$(upd mode)" == "notify" ]]; then
      lm "$wu\\AU" NoAutoUpdate 0
      lm "$wu\\AU" AUOptions 2
    fi
    [[ "$(upd noAutoReboot)" == "true" ]] && lm "$wu\\AU" NoAutoRebootWithLoggedOnUsers 1
    if [[ -n "$(upd activeHoursStart)" && -n "$(upd activeHoursEnd)" ]]; then
      lm "$wu" SetActiveHours 1
      lm "$wu" ActiveHoursStart "$(upd activeHoursStart)"
      lm "$wu" ActiveHoursEnd "$(upd activeHoursEnd)"
    fi
    [[ "$(upd excludeDrivers)" == "true" ]] && lm "$wu" ExcludeWUDriversInQualityUpdate 1
    if [[ -n "$(upd deferFeatureDays)" && "$(upd deferFeatureDays)" -gt 0 ]]; then
      lm "$wu" DeferFeatureUpdates 1
      lm "$wu" DeferFeatureUpdatesPeriodInDays "$(upd deferFeatureDays)"
    fi
    if [[ -n "$(upd deferQualityDays)" && "$(upd deferQualityDays)" -gt 0 ]]; then
      lm "$wu" DeferQualityUpdates 1
      lm "$wu" DeferQualityUpdatesPeriodInDays "$(upd deferQualityDays)"
    fi
  fi

  # --- Defender (остаётся включённым) ---
  dn='Policies\Microsoft\Windows Defender'
  local sh cloud
  sh="$(pj '.tweaks.defender.scanHour // empty')"
  cloud="$(pj '.tweaks.defender.cloud | tostring' 2>/dev/null)"
  if [[ -n "$sh" ]]; then
    lm "$dn\\Scan" ScheduleDay 0
    lm "$dn\\Scan" ScheduleTime $((sh * 60))
    lm "$dn\\Scan" ScanParameters 2
    lm "$dn\\Scan" AvgCPULoadFactor 30
  fi
  if [[ "$cloud" == "false" ]]; then
    lm "$dn\\Spynet" SpynetReporting 0
    lm "$dn\\Spynet" SubmitSamplesConsent 2
  fi
}

# ----------------------------------------------------------------- autounattend.xml
xml_esc() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&apos;/g"; }

write_unattend() {
  local ns='processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"'
  local xu xp pe="" intl="" tzx="" cmds="" order=1 n xl
  xu="$(xml_esc "$USER_NAME")"; xp="$(xml_esc "$PASSWORD")"

  if (( USE_BYPASS )); then
    for n in BypassTPMCheck BypassSecureBootCheck BypassRAMCheck BypassCPUCheck BypassStorageCheck; do
      cmds+="        <RunSynchronousCommand wcm:action=\"add\"><Order>$order</Order><Path>reg add HKLM\\SYSTEM\\Setup\\LabConfig /v $n /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>"$'\n'
      order=$((order+1))
    done
    pe="  <settings pass=\"windowsPE\">
    <component name=\"Microsoft-Windows-Setup\" $ns>
      <RunSynchronous>
${cmds}      </RunSynchronous>
    </component>
  </settings>
"
  fi
  if [[ -n "$LOCALE" ]]; then
    xl="$(xml_esc "$LOCALE")"
    intl="    <component name=\"Microsoft-Windows-International-Core\" $ns>
      <InputLocale>$xl</InputLocale>
      <SystemLocale>$xl</SystemLocale>
      <UserLocale>$xl</UserLocale>
    </component>
"
  fi
  [[ -n "$TZ_NAME" ]] && tzx="      <TimeZone>$(xml_esc "$TZ_NAME")</TimeZone>"$'\n'

  cat > "$ISO_DIR/autounattend.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend">
${pe}  <settings pass="oobeSystem">
${intl}    <component name="Microsoft-Windows-Shell-Setup" $ns>
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
        <ProtectYourPC>3</ProtectYourPC>
      </OOBE>
${tzx}      <UserAccounts>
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
EOF
}

# ----------------------------------------------------------------- выбор редакции
select_edition() {
  local -a ED
  local line i name want="$EDITION" def="" ans
  mapfile -t ED < <(wimlib-imagex info "$SRC_IMG" | awk '/^Index:/{i=$2} /^Name:/{sub(/^Name:[ \t]*/,""); print i "\t" $0}')
  (( ${#ED[@]} )) || die "Не удалось прочитать список редакций из $SRC_IMG"

  if (( LIST_ED )); then
    printf '%sРедакции в образе:%s\n' "$C_CYN" "$C_RST"
    for line in "${ED[@]}"; do printf '  %s  %s\n' "${line%%$'\t'*}" "${line#*$'\t'}"; done
    return 2
  fi

  if [[ -n "$want" ]]; then
    if [[ "$want" =~ ^[0-9]+$ ]]; then
      for line in "${ED[@]}"; do [[ "${line%%$'\t'*}" == "$want" ]] && { IDX="$want"; return 0; }; done
    else
      for line in "${ED[@]}"; do
        name="${line#*$'\t'}"
        [[ "${name,,}" == *"${want,,}" ]] && { IDX="${line%%$'\t'*}"; return 0; }
      done
      for line in "${ED[@]}"; do
        name="${line#*$'\t'}"
        [[ "${name,,}" == *"${want,,}"* ]] && { IDX="${line%%$'\t'*}"; return 0; }
      done
    fi
    die "Редакция '$want' не найдена в образе"
  fi

  if (( ${#ED[@]} == 1 )); then IDX="${ED[0]%%$'\t'*}"; return 0; fi
  for line in "${ED[@]}"; do
    name="${line#*$'\t'}"
    if [[ "$name" =~ Windows\ (10|11)\ Pro$ ]]; then def="${line%%$'\t'*}"; break; fi
  done
  if (( UNATTENDED )); then
    [[ -n "$def" ]] || die "Не удалось выбрать редакцию автоматически, укажи -e"
    IDX="$def"; return 0
  fi
  printf '%sРедакции в образе:%s\n' "$C_CYN" "$C_RST"
  for line in "${ED[@]}"; do printf '  %s  %s\n' "${line%%$'\t'*}" "${line#*$'\t'}"; done
  [[ -z "$def" ]] && def="${ED[0]%%$'\t'*}"
  read -r -p "Индекс редакции [Enter = $def]: " ans
  IDX="${ans:-$def}"
  return 0
}

# ----------------------------------------------------------------- сопоставление шаблонов приложений
app_matches() {   # имя, список шаблонов (по строке)
  local name="${1,,}" pat
  while IFS= read -r pat; do
    [[ -z "$pat" ]] && continue
    # shellcheck disable=SC2053
    [[ "$name" == ${pat,,} ]] && return 0
  done <<<"$2"
  return 1
}

# =============================================================================
#  ГЛАВНАЯ ЛОГИКА
# =============================================================================
printf '\n  %sWinForge %s (Linux) - Windows 10 Pro / 11 image builder%s\n' "$C_CYN" "$VERSION" "$C_RST"
printf '  %sТолько официальные ISO Microsoft. Для личного использования.%s\n\n' "$C_DIM" "$C_RST"

ensure_deps
(( DEPS_ONLY )) && { ok "Зависимости установлены."; exit 0; }

[[ -e /dev/fuse ]] || modprobe fuse >/dev/null 2>&1
[[ -e /dev/fuse ]] || die "Нет /dev/fuse (нужен для монтирования WIM). В контейнере разреши --device /dev/fuse."
[[ "$WORKDIR" == *" "* ]] && die "Путь рабочей папки не должен содержать пробелов."

if [[ -z "$ISO_IN" ]]; then
  (( UNATTENDED )) && die "Укажи путь к ISO: $0 /путь/до/образа.iso"
  read -r -p "Путь к ISO-файлу: " ISO_IN
fi
ISO_IN="${ISO_IN%\"}"; ISO_IN="${ISO_IN#\"}"; ISO_IN="${ISO_IN/#\~/$HOME}"
[[ -f "$ISO_IN" ]] || die "Файл не найден: $ISO_IN"
ISO_IN="$(readlink -f "$ISO_IN")"

if [[ -n "$VERIFY" ]]; then
  say "Проверяю SHA256 ISO..."
  h="$(sha256sum "$ISO_IN" | awk '{print toupper($1)}')"
  [[ "$h" == "${VERIFY^^}" ]] || die "SHA256 не совпал! Ожидалось ${VERIFY^^}, получено $h"
  ok "SHA256 совпал"
fi

# профиль (до долгой распаковки, чтобы поймать опечатки сразу)
if [[ -z "$PROFILE" ]]; then
  if (( UNATTENDED )); then PROFILE="extreme"
  else
    show_profiles
    read -r -p "Профиль [Enter = extreme]: " PROFILE
    PROFILE="${PROFILE:-extreme}"
  fi
fi
PROFILE_JSON="$(load_profile "$PROFILE")" || die "Не удалось загрузить профиль '$PROFILE'"
ok "Профиль: $(pj '.name') - $(pj '.description')"

# место на диске
mkdir -p "$WORKDIR" || die "Не могу создать $WORKDIR"
avail="$(df -BG --output=avail "$WORKDIR" | tail -n1 | tr -dc '0-9')"
(( ${avail:-0} >= 25 )) || die "Мало места в $WORKDIR: свободно ${avail:-0} ГБ, нужно минимум 25 ГБ"

# ---------------- 1. Распаковка ISO ----------------
step "Распаковка ISO"
rm -rf -- "$WORKDIR"; mkdir -p "$ISO_DIR" "$MNT" "$BMNT" "$REGDIR"
"$SEVENZ" x -y -o"$ISO_DIR" "$ISO_IN" >/dev/null || die "Не удалось распаковать ISO ($SEVENZ)"
chmod -R u+rwX "$ISO_DIR"
SRC_IMG="$(find "$ISO_DIR/sources" -maxdepth 1 -type f \( -iname 'install.wim' -o -iname 'install.esd' \) | head -n1)"
[[ -n "$SRC_IMG" ]] || die "В образе нет sources/install.wim или install.esd"

IDX=""
select_edition; rc=$?
(( rc == 2 )) && { SUCCESS=1; exit 0; }
IMG_NAME="$(wimlib-imagex info "$SRC_IMG" | awk -v i="$IDX" '/^Index:/{cur=$2} /^Name:/ && cur==i {sub(/^Name:[ \t]*/,""); print; exit}')"
BUILD="$(wimlib-imagex info "$SRC_IMG" "$IDX" | awk '/^Build:/{print $2; exit}')"
if [[ "$BUILD" =~ ^[0-9]+$ ]]; then
  (( BUILD >= 22000 )) && IS11=1 || IS11=0
else
  BUILD=0; [[ "$IMG_NAME" == *11* ]] && IS11=1 || IS11=0
fi
(( IS11 )) && OS_LABEL="Windows11" || OS_LABEL="Windows10"
ok "Образ: $IMG_NAME (build $BUILD) -> $OS_LABEL"
(( IS11 )) || warn "Windows 10: поддержка 22H2 закончилась 14.10.2025, без программы ESU обновления безопасности не приходят."
USE_BYPASS=0; (( IS11 && ! NO_BYPASS )) && USE_BYPASS=1

# пользователь, пароль, вывод
if [[ -z "$USER_NAME" ]]; then
  if (( UNATTENDED )); then USER_NAME="User"
  else read -r -p "Имя локального пользователя [Enter = User]: " USER_NAME; USER_NAME="${USER_NAME:-User}"; fi
fi
if (( ! HAVE_PASSWORD && ! UNATTENDED )); then read -r -p "Пароль (Enter = без пароля): " PASSWORD; fi
if [[ -z "$OUT" ]]; then
  OUT="$START_DIR/WinForge_${OS_LABEL}_$(pj '.name')_$(date +%Y%m%d).iso"
fi

if (( ! UNATTENDED )); then
  printf '\n%s--- Параметры сборки ---%s\n' "$C_CYN" "$C_RST"
  echo "  Система   : $IMG_NAME"
  echo "  Профиль   : $(pj '.name')"
  echo "  Формат    : $FORMAT"
  echo "  Диск      : $( (( HDD )) && echo 'HDD (SysMain остаётся)' || echo SSD )"
  echo "  Обход TPM : $( (( USE_BYPASS )) && echo да || echo нет )"
  echo "  Польз.    : $USER_NAME"
  echo "  Результат : $OUT"
  read -r -p "Начать сборку? [Y/n] " go
  [[ "$go" =~ ^[nNнН] ]] && { say "Отменено."; SUCCESS=1; exit 0; }
fi

# ---------------- 2. Экспорт редакции ----------------
step "Экспорт выбранной редакции в WIM"
WIM="$ISO_DIR/sources/install.wim.new"
wimlib-imagex export "$SRC_IMG" "$IDX" "$WIM" --compress=LZX >/dev/null || die "wimlib export не удался"
rm -f -- "$SRC_IMG"
mv -f -- "$WIM" "$ISO_DIR/sources/install.wim"
WIM="$ISO_DIR/sources/install.wim"
SIZE_BEFORE="$(stat -c %s "$WIM")"

# ---------------- 3. Монтирование ----------------
step "Монтирование образа (FUSE)"
wimlib-imagex mountrw "$WIM" 1 "$MNT" >/dev/null 2>&1 || die "Не удалось смонтировать WIM (нужен FUSE и права root)"
IMG_MOUNTED=1
HV_SOFT="$MNT/Windows/System32/config/SOFTWARE"
HV_SYS="$MNT/Windows/System32/config/SYSTEM"
HV_USER="$MNT/Users/Default/NTUSER.DAT"
for f in "$HV_SOFT" "$HV_SYS" "$HV_USER"; do [[ -f "$f" ]] || die "Не найден куст реестра: $f"; done

# ---------------- 4. Приложения ----------------
step "Удаление предустановленных приложений"
RM_PAT="$(pj '.removeApps[]?')"
[[ ${#REMOVE_APPS[@]} -gt 0 ]] && RM_PAT+=$'\n'"$(printf '%s\n' "${REMOVE_APPS[@]}")"
KP_PAT="$(pj '.keepApps[]?')"
[[ ${#KEEP_APPS[@]} -gt 0 ]] && KP_PAT+=$'\n'"$(printf '%s\n' "${KEEP_APPS[@]}")"

REMOVED_APPS=(); REMOVED_SVC=(); REMOVED_TASKS=()
INBOX='\Microsoft\Windows\CurrentVersion\Appx\AppxAllUserStore\InboxApplications'
while IFS= read -r k; do
  [[ -z "$k" ]] && continue
  name="${k%%_*}"
  app_matches "$name" "$RM_PAT" || continue
  if app_matches "$name" "$KP_PAT"; then dim "  = оставляю $name"; continue; fi
  dim "  - $name"
  rm -rf -- "$MNT/Program Files/WindowsApps/$k"
  DELM+=("Microsoft\\Windows\\CurrentVersion\\Appx\\AppxAllUserStore\\InboxApplications\\$k")
  lm "Microsoft\\Windows\\CurrentVersion\\Appx\\AppxAllUserStore\\Deprovisioned\\${name}_${k##*_}" "" 0
  REMOVED_APPS+=("$name")
done < <(hive_children "$HV_SOFT" "$INBOX")
(( ${#REMOVED_APPS[@]} )) || warn "Список InboxApplications пуст или не прочитан - приложения не удалены"

# ---------------- 5. Компоненты Windows ----------------
step "Компоненты Windows и ResetBase"
dim "  пропуск: на Linux нет DISM (ResetBase и удаление компонентов недоступны)"

# ---------------- 6. Edge / WebView2 / OneDrive ----------------
step "Удаление Edge, WebView2, OneDrive"
RM_EDGE=0; RM_WV=0; RM_OD=0
flag removeEdge && RM_EDGE=1
flag removeWebView2 && RM_WV=1
flag removeOneDrive && RM_OD=1
X86="$MNT/Program Files (x86)/Microsoft"
if (( RM_EDGE )); then
  rm -rf -- "$X86/Edge" "$X86/EdgeCore" "$MNT/Program Files/Microsoft/Edge" \
            "$MNT/Windows/SystemApps/Microsoft.MicrosoftEdge_8wekyb3d8bbwe"
fi
if (( RM_WV )); then
  rm -rf -- "$X86/EdgeWebView" "$MNT/Windows/System32/Microsoft-Edge-WebView"
  find "$MNT/Windows/WinSxS" -maxdepth 1 -type d -iname '*microsoft-edge-webview*' -exec rm -rf -- {} + 2>/dev/null
fi
(( RM_EDGE && RM_WV )) && rm -rf -- "$X86/EdgeUpdate"
if (( RM_OD )); then
  rm -f -- "$MNT/Windows/System32/OneDriveSetup.exe" "$MNT/Windows/SysWOW64/OneDriveSetup.exe"
fi

# ---------------- 7. Реестр, службы, задачи ----------------
step "Настройка реестра, служб и задач планировщика"
build_tweaks

# службы: отключаем только существующие
mapfile -t SVC_LIST < <(pj '.disableServices[]?')
(( HDD )) || { mapfile -t SSD_LIST < <(pj '.disableServicesSsd[]?'); SVC_LIST+=("${SSD_LIST[@]}"); }
EXISTING_SVC="$(hive_children "$HV_SYS" '\ControlSet001\Services')"
for svc in "${SVC_LIST[@]}"; do
  [[ -z "$svc" ]] && continue
  if grep -qixF -- "$svc" <<<"$EXISTING_SVC"; then
    lsy "Services\\$svc" Start 4
    REMOVED_SVC+=("$svc")
  fi
done
(( RM_EDGE )) && DELS+=("Services\\MicrosoftEdgeElevationService")
(( RM_EDGE && RM_WV )) && DELS+=("Services\\edgeupdate" "Services\\edgeupdatem")

# задачи планировщика: файлы + записи TaskCache
TASKS_ROOT="$MNT/Windows/System32/Tasks"
TREE='Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tree'
while IFS= read -r tf; do
  [[ -z "$tf" ]] && continue
  tfp="${tf//\\//}"
  if [[ -d "$TASKS_ROOT/Microsoft/Windows/$tfp" ]]; then
    rm -rf -- "$TASKS_ROOT/Microsoft/Windows/$tfp"
    DELM+=("$TREE\\Microsoft\\Windows\\$tf")
    REMOVED_TASKS+=("Microsoft\\Windows\\$tf")
  fi
done < <(pj '.removeTaskFolders[]?')
TASK_PATS=()
(( RM_EDGE && RM_WV )) && TASK_PATS+=('MicrosoftEdgeUpdate*')
(( RM_OD )) && TASK_PATS+=('OneDrive*')
for pat in "${TASK_PATS[@]}"; do
  while IFS= read -r tfile; do
    [[ -z "$tfile" ]] && continue
    fn="$(basename "$tfile")"
    rm -f -- "$tfile"
    DELM+=("$TREE\\$fn")
    REMOVED_TASKS+=("$fn")
  done < <(find "$TASKS_ROOT" -maxdepth 1 -type f -name "$pat" 2>/dev/null)
done

# следы Edge в реестре (политики EdgeUpdate/WebView2 НЕ создаём - установка WebView2 приложениями не блокируется)
if (( RM_EDGE )); then
  DELM+=('Microsoft\Edge' 'WOW6432Node\Microsoft\Edge'
         'Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge'
         'WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge')
fi
if (( RM_WV )); then
  DELM+=('WOW6432Node\Microsoft\EdgeWebView'
         'WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft EdgeWebView')
fi
if (( RM_EDGE && RM_WV )); then
  DELM+=('Microsoft\EdgeUpdate' 'WOW6432Node\Microsoft\EdgeUpdate'
         'Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge Update'
         'WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge Update')
fi

# применяем: сначала удаления, потом значения
emit_del DELM 'HKEY_LOCAL_MACHINE\SOFTWARE' "$REGDIR/soft_del.reg"
emit_del DELS 'HKEY_LOCAL_MACHINE\SYSTEM'   "$REGDIR/sys_del.reg" 'ControlSet001'
emit_reg LM   'HKEY_LOCAL_MACHINE\SOFTWARE' "$REGDIR/soft.reg"
emit_reg LS   'HKEY_LOCAL_MACHINE\SYSTEM'   "$REGDIR/sys.reg" 'ControlSet001'
emit_reg LU   'HKEY_LOCAL_MACHINE\NTUSER'   "$REGDIR/user.reg"
if (( RM_OD )); then
  printf '\n[HKEY_LOCAL_MACHINE\\NTUSER\\Software\\Microsoft\\Windows\\CurrentVersion\\Run]\n"OneDriveSetup"=-\n' >> "$REGDIR/user.reg"
fi

reg_merge "$HV_SOFT" 'HKEY_LOCAL_MACHINE\SOFTWARE' "$REGDIR/soft_del.reg" || dim "  (удаление ключей в SOFTWARE не применилось - см. предупреждение выше)"
reg_merge "$HV_SYS"  'HKEY_LOCAL_MACHINE\SYSTEM'   "$REGDIR/sys_del.reg"  || true
reg_merge "$HV_SOFT" 'HKEY_LOCAL_MACHINE\SOFTWARE' "$REGDIR/soft.reg"
reg_merge "$HV_SYS"  'HKEY_LOCAL_MACHINE\SYSTEM'   "$REGDIR/sys.reg"
reg_merge "$HV_USER" 'HKEY_LOCAL_MACHINE\NTUSER'   "$REGDIR/user.reg"
TWEAK_COUNT=$(( ${#LM[@]} + ${#LS[@]} + ${#LU[@]} ))

# ---------------- 8. Сохранение ----------------
step "Сохранение изменений install.wim"
sync
wimlib-imagex unmount "$MNT" --commit >/dev/null 2>&1 || die "Не удалось сохранить изменения (unmount --commit)"
IMG_MOUNTED=0

# ---------------- 9. Упаковка ----------------
step "Финальная упаковка install.$FORMAT"
if [[ "$FORMAT" == esd ]]; then
  say "  solid-сжатие LZMS: долго и требует несколько ГБ ОЗУ..."
  wimlib-imagex export "$WIM" 1 "$ISO_DIR/sources/install.esd" --solid >/dev/null || die "Не удалось создать install.esd"
  rm -f -- "$WIM"
  FINAL_IMG="$ISO_DIR/sources/install.esd"
else
  wimlib-imagex export "$WIM" 1 "$ISO_DIR/sources/install.final.wim" --compress=LZX >/dev/null || die "Не удалось пересжать install.wim"
  rm -f -- "$WIM"
  mv -f -- "$ISO_DIR/sources/install.final.wim" "$WIM"
  FINAL_IMG="$WIM"
fi
SIZE_AFTER="$(stat -c %s "$FINAL_IMG")"
if (( SIZE_AFTER > 4000000000 )); then
  if [[ "$FORMAT" == wim ]]; then
    say "  образ больше 4 ГБ - режу на install.swm (Windows Setup это понимает)"
    wimlib-imagex split "$WIM" "$ISO_DIR/sources/install.swm" 3800 >/dev/null || die "Не удалось разрезать WIM"
    rm -f -- "$WIM"
  else
    warn "install.esd больше 4 ГБ: ISO9660 может не вместить такой файл. Используй -f wim (будет разрезан на .swm)."
  fi
fi

# ---------------- 10. boot.wim ----------------
step "Патч boot.wim (обход TPM/RAM/Secure Boot)"
if (( USE_BYPASS )); then
  BOOT_WIM="$(find "$ISO_DIR/sources" -maxdepth 1 -type f -iname 'boot.wim' | head -n1)"
  if [[ -n "$BOOT_WIM" ]]; then
    wimlib-imagex mountrw "$BOOT_WIM" 2 "$BMNT" >/dev/null 2>&1 || die "Не удалось смонтировать boot.wim"
    BOOT_MOUNTED=1
    {
      printf 'Windows Registry Editor Version 5.00\n\n[HKEY_LOCAL_MACHINE\\SYSTEM\\Setup\\LabConfig]\n'
      for n in BypassTPMCheck BypassSecureBootCheck BypassRAMCheck BypassCPUCheck BypassStorageCheck; do
        printf '"%s"=dword:00000001\n' "$n"
      done
      printf '\n[HKEY_LOCAL_MACHINE\\SYSTEM\\Setup\\MoSetup]\n"AllowUpgradesWithUnsupportedTPMOrCPU"=dword:00000001\n'
    } > "$REGDIR/boot.reg"
    reg_merge "$BMNT/Windows/System32/config/SYSTEM" 'HKEY_LOCAL_MACHINE\SYSTEM' "$REGDIR/boot.reg"
    sync
    wimlib-imagex unmount "$BMNT" --commit >/dev/null 2>&1 || die "Не удалось сохранить boot.wim"
    BOOT_MOUNTED=0
  else
    warn "boot.wim не найден - пропуск"
  fi
  APPR="$(find "$ISO_DIR/sources" -maxdepth 1 -type f -iname 'appraiserres.dll' | head -n1)"
  [[ -n "$APPR" ]] && : > "$APPR"
else
  dim "  пропуск (Windows 10 или указан --no-bypass)"
fi

# ---------------- 11. autounattend.xml ----------------
step "Создание autounattend.xml"
write_unattend

# ---------------- 12. Сборка ISO ----------------
step "Сборка ISO через xorriso"
ETFS="$(find "$ISO_DIR/boot" -maxdepth 1 -type f -iname 'etfsboot.com' | head -n1)"
EFI="$(find "$ISO_DIR/efi/microsoft/boot" -maxdepth 1 -type f -iname 'efisys_noprompt.bin' 2>/dev/null | head -n1)"
[[ -n "$EFI" ]] || EFI="$(find "$ISO_DIR/efi/microsoft/boot" -maxdepth 1 -type f -iname 'efisys.bin' 2>/dev/null | head -n1)"
[[ -n "$ETFS" && -n "$EFI" ]] || die "Не найдены загрузочные файлы etfsboot.com / efisys.bin"
ETFS_REL="${ETFS#"$ISO_DIR"/}"; EFI_REL="${EFI#"$ISO_DIR"/}"

TMP_ISO="$WORKDIR/out.iso"
xorriso -as mkisofs -iso-level 3 -full-iso9660-filenames -J -joliet-long -volid WINFORGE \
  -b "$ETFS_REL" -no-emul-boot -boot-load-size 8 \
  -eltorito-alt-boot -e "$EFI_REL" -no-emul-boot \
  -o "$TMP_ISO" "$ISO_DIR" >"$WORKDIR/xorriso.log" 2>&1 || { tail -n 20 "$WORKDIR/xorriso.log"; KEEP_WORK=1; die "xorriso завершился с ошибкой (лог: $WORKDIR/xorriso.log)"; }
mkdir -p "$(dirname "$OUT")"
mv -f -- "$TMP_ISO" "$OUT"
if [[ -n "${SUDO_UID:-}" ]]; then chown "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" "$OUT" 2>/dev/null; fi

# ---------------- 13. Хэш и отчёт ----------------
step "SHA256 и отчёт о сборке"
HASH="$(sha256sum "$OUT" | awk '{print toupper($1)}')"
printf '%s *%s\n' "$HASH" "$(basename "$OUT")" > "$OUT.sha256"
human() { awk -v b="$1" 'BEGIN{printf "%.2f ГБ", b/1073741824}'; }
{
  echo "# WinForge $VERSION (Linux) - отчёт о сборке"
  echo
  echo "- **Система**: $IMG_NAME"
  echo "- **Профиль**: $(pj '.name')"
  echo "- **Формат образа**: $FORMAT"
  echo "- **Размер образа до**: $(human "$SIZE_BEFORE")"
  echo "- **Размер образа после**: $(human "$SIZE_AFTER")"
  echo "- **Размер ISO**: $(human "$(stat -c %s "$OUT")")"
  echo "- **SHA256**: $HASH"
  echo
  echo "## Удалённые приложения (${#REMOVED_APPS[@]})"
  if (( ${#REMOVED_APPS[@]} )); then printf -- '- %s\n' "${REMOVED_APPS[@]}"; fi
  echo
  echo "## Отключённые службы (${#REMOVED_SVC[@]})"
  if (( ${#REMOVED_SVC[@]} )); then printf -- '- %s\n' "${REMOVED_SVC[@]}"; fi
  echo
  echo "## Удалённые задачи планировщика (${#REMOVED_TASKS[@]})"
  if (( ${#REMOVED_TASKS[@]} )); then printf -- '- %s\n' "${REMOVED_TASKS[@]}"; fi
  echo
  echo "Применено параметров реестра: $TWEAK_COUNT"
  echo "Не выполнялось на Linux: ResetBase, удаление компонентов Windows (нет DISM)."
} > "$OUT.report.md"
if [[ -n "${SUDO_UID:-}" ]]; then chown "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" "$OUT.sha256" "$OUT.report.md" 2>/dev/null; fi

echo
ok "ГОТОВО: $OUT"
say "ISO $(human "$(stat -c %s "$OUT")"), образ $(human "$SIZE_BEFORE") -> $(human "$SIZE_AFTER")"
dim "SHA256: $HASH"
dim "Отчёт: $OUT.report.md"
SUCCESS=1
exit 0
