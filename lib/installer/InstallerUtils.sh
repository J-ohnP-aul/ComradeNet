#!/usr/bin/env bash

if [ "${InstallerUtilsVersion-}" ]; then return 0; fi
readonly InstallerUtilsVersion="1.0"

InstallerUtilsWorkspacePath="/tmp/verspace"

InstallerUtilsOutputDevice="/dev/stdout"

InstallerUtilsNoticeMark="*"

PackageManagerLog="$InstallerUtilsWorkspacePath/package_manager.log"

# Respect pre-set or readonly value to avoid assignment errors under set -u/-r.
if ! declare -p InstallerUtilsInstalledPackagesFile >/dev/null 2>&1; then
  InstallerUtilsInstalledPackagesFile="${COMRADENETPath:-$PWD}/preferences/installed_packages.list"
fi

# Ensure install-tracking file exists so we can later uninstall only what we added.
mkdir -p "${InstallerUtilsInstalledPackagesFile%/*}" 2>/dev/null
touch "$InstallerUtilsInstalledPackagesFile" 2>/dev/null

# Detect whether a package is already installed for supported package managers.
installer_utils_package_installed() {
  local pkg="$1"
  case "$PackageManagerCLT" in
    apt) dpkg -s "$pkg" >/dev/null 2>&1 ;;
    pacman) pacman -Qi "$pkg" >/dev/null 2>&1 ;;
    yum|dnf) rpm -q "$pkg" >/dev/null 2>&1 ;;
    zypp|zypper) rpm -q "$pkg" >/dev/null 2>&1 ;;
    emerge) equery list -e "$pkg" >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

# Remember packages that were newly installed by comradenet so they can be removed safely.
installer_utils_log_new_install() {
  local pkg="$1"
  grep -qx "$PackageManagerCLT:$pkg" "$InstallerUtilsInstalledPackagesFile" 2>/dev/null || echo "$PackageManagerCLT:$pkg" >> "$InstallerUtilsInstalledPackagesFile"
}

installer_utils_run_spinner() {
  local pid=$1
  local delay=0.15
  local spinstr="|/-\\"

  tput civis
  while [ "$(ps a | awk '{print $1}' | grep $pid)" ]; do
    local temp=${spinstr#?}
    printf " [%c]  " "$spinstr"
    local spinstr=$temp${spinstr%"$temp"}
    sleep $delay
    printf "\b\b\b\b\b\b"
  done

  printf "    \b\b\b\b"
  tput cnorm
}

# Parameters: $1 - CLI Tools required array $2 - CLI Tools missing array (will be populated)
installer_utils_check_dependencies() {
  if [ ! "$1" ]; then return 1; fi

  local __installer_utils_check_dependencies__CLIToolsInfo=("${!1}")
  InstallerUtilsCheckDependencies=()

  local __installer_utils_check_dependencies__CLIToolInfo
  for __installer_utils_check_dependencies__CLIToolInfo in "${__installer_utils_check_dependencies__CLIToolsInfo[@]}"; do
    local __installer_utils_check_dependencies__CLITool=${__installer_utils_check_dependencies__CLIToolInfo/:*/}
    local __installer_utils_check_dependencies__identifier="$(printf "%-44s" "$__installer_utils_check_dependencies__CLITool")"
    local __installer_utils_check_dependencies__state=".....$CGrn OK.$CClr"

    if ! hash "$__installer_utils_check_dependencies__CLITool" 2>/dev/null; then
      __installer_utils_check_dependencies__state="$CRed Missing!$CClr"
        if [ $COMRADENETSkipDependencies -eq 0 ];then
            InstallerUtilsCheckDependencies+=("$__installer_utils_check_dependencies__CLIToolInfo")
        else
            COMRADENETMissingDependencies=1
        fi
    fi

    format_center_literals "$InstallerUtilsNoticeMark ${__installer_utils_check_dependencies__identifier// /.}$__installer_utils_check_dependencies__state"
    echo -e "$FormatCenterLiterals"
  done

  if [ ${#InstallerUtilsCheckDependencies[@]} -gt 0 ]; then return 2; fi
}

# Parameters: $1 - CLI Tools missing array (will be installed) $2 - substitutes array
installer_utils_run_dependencies() {
  if [ ! "$1" ]; then return 1; fi
  if ! ping -q -w 1 -c 1 8.8.8.8  &> /dev/null; then
    format_center_literals "[${CRed}!$CClr] ${CBYel}No internet connection found!$CClr"
    echo -e "\n\n$FormatCenterLiterals"

    format_center_literals "[ ${CSRed}CANNOT CONTINUE${CClr} ]"
    echo -e "$FormatCenterLiterals"; sleep 3

    return 3
  fi

  # The array below holds all the packages that will be installed.
  local __installer_utils_run_dependencies__dependenciesInfo=("${!1}")

  local __installer_utils_run_dependencies__managers=("$COMRADENETLibPath/installer/managers/"*)

  local __installer_utils_run_dependencies__manager
  for __installer_utils_run_dependencies__manager in "${__installer_utils_run_dependencies__managers[@]}"; do
    source "$__installer_utils_run_dependencies__manager"
    if [ "$PackageManagerCLT" ]; then break; fi
  done

  if [ ! "$PackageManagerCLT" ]; then
    format_center_literals "${CRed}[ ~ No Suitable Package Manager Found ~ ]$CClr";echo
    sleep 3
    return 2
  fi

  check_package_manager
  prep_package_manager

  unset __installer_utils_run_dependencies__installerStatus

  for __installer_utils_run_dependencies__dependencyInfo in "${__installer_utils_run_dependencies__dependenciesInfo[@]}"; do
    local __installer_utils_run_dependencies__target=${__installer_utils_run_dependencies__dependencyInfo/:*/}
    local __installer_utils_run_dependencies__packages=${__installer_utils_run_dependencies__dependencyInfo/*:/}
    unset __installer_utils_run_dependencies__packageStatus

    local __installer_utils_run_dependencies__package
    for __installer_utils_run_dependencies__package in ${__installer_utils_run_dependencies__packages//|/ }; do
      clear
        local __installer_utils_run_dependencies__wasInstalled=1
        if type -t installer_utils_package_installed &>/dev/null; then
          installer_utils_package_installed "$__installer_utils_run_dependencies__package"
          __installer_utils_run_dependencies__wasInstalled=$?
        fi

        if $PackageManagerCLT $PackageManagerCLTInstallOptions $__installer_utils_run_dependencies__package; then
            local __installer_utils_run_dependencies__packageStatus="installed"
            # Only log packages we actually installed now (were previously absent).
            if [ $__installer_utils_run_dependencies__wasInstalled -ne 0 ]; then
              installer_utils_log_new_install "$__installer_utils_run_dependencies__package"
            fi
            break
        fi
    done

    if [ -z ${__installer_utils_run_dependencies__packageStatus+x} ]; then
      __installer_utils_run_dependencies__installerStatus="failed"
      break
    fi
  done

  unprep_package_manager

  if [ "$__installer_utils_run_dependencies__installerStatus" = "failed" ]; then
    return 3
  fi
}

# COMRADENETSCRIPT END
