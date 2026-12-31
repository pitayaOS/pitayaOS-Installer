#!/bin/bash
# Copyright 2026 Alex Garcia
# SPDX-License-Identifier: Apache-2.0
# join-wifi.sh <file> [interface]: gives macOS a Wi-Fi network for good and for every account, and joins it. As root, in the installed system; nobody has to be logged in. Wi-Fi is switched on and stays on.
# The file, which only root should be able to read: line 1 the network's name, line 2 its password (8 to 63 characters) or its key of 64 hexadecimal digits, nothing for an open network. The password goes into
# no argument, but the name into networksetup's. Best from a job of launchd's: by sudo or ssh macOS may put the password into another keychain, and then the network has to be in range.
# Ends with 0: joined, and kept. 3: kept, but not joined now; macOS does it by itself later if the password is right (not if the network is hidden or takes WPA3 only: then run this again near it).
# 4: not joined; macOS knew the network before, and what it knew is unchanged. 5: joined, but macOS has not kept it for every account. 1: not kept, nothing done.
# If the Mac was on another network and the join failed, it goes back there before this ends. That takes some minutes, and goes on if the ssh session that began it breaks meanwhile.
trap '' HUP PIPE
export PATH=/usr/bin:/bin:/usr/sbin:/sbin; unset __OSINSTALL_ENVIRONMENT name key dev said known others before
{ IFS= read -r name; IFS= read -r key; } < "${1:?file}"; name=${name%$'\r'}; key=${key%$'\r'}; wanted=${2:-}; chain=/Library/Keychains/System.keychain; tab=$'\t'
[ -n "$name" ] || { echo "join-wifi: no name"; exit 1; }
length=$(LC_ALL=C; printf %s "${#key}")
[ "$length" = 0 ] || { [ "$length" -ge 8 ] && [ "$length" -le 63 ]; } || { [ "$length" = 64 ] && [ -z "${key//[0-9a-fA-F]/}" ]; } || { echo "join-wifi: no password has this length"; exit 1; }

list() { networksetup -listpreferredwirelessnetworks "$dev" 2>/dev/null | sed -n "s/^$tab//p"; }
listed() { list | grep -qxF -- "$name"; }
stored() { listed && { [ -z "$key" ] || security find-generic-password -s AirPort -a "$name" $chain > /dev/null 2>&1; }; } # networksetup does not say if the keychain did not take the password
joined() { ipconfig getifaddr "$dev" 2>/dev/null | grep -qv '^169\.254\.'; } # with an address from the network. Which network it is, macOS does not tell, not even root
within() { local n; for ((n = 0; n < $1; n++)); do joined && return 0; sleep 1; done; joined; }
keep() { # WPA2 stands for WPA2 and WPA3 mixed too. networksetup takes any word that it does not know, such as WPA3, for an open network. On a network that is listed already this does nothing
    if [ -n "$key" ]; then printf '%s\n' "$key" | networksetup -addpreferredwirelessnetworkatindex "$dev" "$name" 0 WPA2 - > /dev/null 2>&1
    else networksetup -addpreferredwirelessnetworkatindex "$dev" "$name" 0 OPEN > /dev/null 2>&1; fi; stored; }
unlist() { networksetup -removepreferredwirelessnetwork "$dev" "$name" > /dev/null 2>&1; }
byname() { # looks for the name and joins. Only then macOS keeps the new password and the kind of network that it found (hidden, WPA3 only). networksetup's exit code is always 0; it says something if it failed
    if [ -n "$key" ]; then said=$(printf '%s\n' "$key" | networksetup -setairportnetwork "$dev" "$name" - 2>&1); else said=$(networksetup -setairportnetwork "$dev" "$name" 2>&1); fi; [ -z "$said" ]; }

back() { # to the network from before, on which somebody may depend. macOS mostly does it by itself
    [ -z "$before" ] || within 20 && return; networksetup -setairportpower "$dev" off > /dev/null 2>&1; sleep 3; networksetup -setairportpower "$dev" on > /dev/null 2>&1; within 60; }

[ -n "$wanted" ] && port=$(networksetup -listallhardwareports 2>/dev/null | awk -v wanted="$wanted" '/^Hardware Port: / { sub(/^Hardware Port: /, ""); port = $0 } /^Device: / && $2 == wanted { print port; exit }') && [ -n "$port" ] && [ "$port" != Wi-Fi ] && {
    echo "join-wifi: $wanted is not a Wi-Fi interface"; exit 1; }
for ((t = 0; t < 60; t++)); do # the driver and airportd may still be starting
    dev=$(networksetup -listallhardwareports 2>/dev/null | awk -v wanted="$wanted" '/^Hardware Port: / { wifi = /: Wi-Fi$/ } /^Device: / && wifi && (wanted == "" || $2 == wanted) { print $2; exit }')
    [ -n "$dev" ] && networksetup -setairportpower "$dev" on > /dev/null 2>&1 && networksetup -getairportpower "$dev" 2>/dev/null | grep -q ': On$' && break; dev=; sleep 2
done
[ -n "$dev" ] || { echo "join-wifi: no Wi-Fi interface${wanted:+ with the name $wanted}"; exit 1; }
joined && before=1; listed && known=1; { joined || [ -n "$(list)" ]; } && others=1 # then an address may come from another network than ours

if [ -z "$known" ]; then
    for ((t = 0; t < 3; t++)); do keep && break; unlist; sleep 2; done
    [ -z "$others" ] && stored && within 25 && { echo "join-wifi: joined and kept, by itself"; exit 0; }
fi
for ((t = 0; t < 3; t++)); do # a single refusal may be a passing fault
    byname && for ((u = 0; u < 10; u++)); do stored && break; sleep 1; done
    [ -z "$said" ] && { stored || { echo "join-wifi: joined, but macOS has not kept the network for every account"; exit 5; }; within 30 && { echo "join-wifi: joined and kept, by name"; exit 0; }; echo "join-wifi: joined and kept, but the network has given no address yet"; exit 3; }
    sleep 2
done
back
case $said in *"Failed to join"*) why="the network refused, so the password may be wrong";; *) why="the network was not found";; esac
[ -n "$known" ] && { echo "join-wifi: not joined, and what macOS knew is unchanged: $why"; exit 4; }
stored || keep && { echo "join-wifi: kept, not joined now: $why"; exit 3; }
unlist; echo "join-wifi: NOT kept: $why"; exit 1
