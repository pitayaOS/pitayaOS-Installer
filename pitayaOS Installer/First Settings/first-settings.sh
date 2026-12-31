#!/bin/bash
# first-settings.sh: what somebody chose under "Settings for macOS" in pitayaOS Installer, on the Raspberry Pi, once.
# launchd starts it as root. It waits until Apple's setup is done and the first account has its folder, sets what the list says, and takes itself away. If something fails, the next two starts try again.
# An empty file stays, so that a later package with the same list never undoes what the person has changed since.
# The tests give a folder that stands for the drive.
set -u; R="${1:-}"; export PATH="${R:+$R/bin:}/usr/bin:/bin:/usr/sbin:/sbin"; umask 022
F="$R/Library/Application Support/pitayaOS/First Settings"; J="$R/Library/LaunchDaemons/io.xcr.pitayaOS.first-settings.plist"; C="$R/etc/ssh/sshd_config.d/010-pitayaOS.conf"; M="$R/private/var/db/.pitayaOSFirstSettingsDone"
exec >> "$R/private/var/log/pitayaOS-first-settings.log" 2>&1
say() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }
value() { awk -F '\t' -v k="$1" '$1 == k { print $2 }' "$F/list"; }
pi() { "$R/usr/local/bin/raspi-config" nonint "$@"; }
gone() { rm -f "$J" "$F/list" "$F/tries" "$F/first-settings.sh" "$F/join-wifi.sh" "$F/wifi" "$F/wifi.new" "$F/kept"; rmdir "$F" "$(dirname "$F")" 2> /dev/null; exit 0; }
finished() { : > "$M"; gone; }
# The person who made the first account, and the folder of theirs
person() { dscl . -list /Users UniqueID | awk '$2 >= 501 && $1 !~ /^_/ { print $2, $1 }' | sort -n | awk 'NR == 1 { print $2 }'; }
home() { dscl . -read "/Users/$1" NFSHomeDirectory | sed 's/^NFSHomeDirectory: *//'; }

# The Wi-Fi network's key lies beside the setup package on the start partition, where every program can read it. It is taken from there at once, for root alone. Only from the drive that macOS is on
secret() {
    local whole part at n own; [ "$(value wifi)" = on ] && [ ! -e "$F/wifi" ] || return 0
    whole="$(diskutil info -plist / | plutil -extract APFSPhysicalStores.0.APFSPhysicalStore raw -)"; case "$whole" in disk[0-9]*s[0-9]*) whole="${whole%s*}";; *) return 1;; esac
    for ((n = 0; n < 32; n++)); do
        part="$(diskutil list -plist "$whole" | plutil -extract "AllDisksAndPartitions.0.Partitions.$n.DeviceIdentifier" raw - 2> /dev/null)" || break
        own=; at="$(diskutil info -plist "$part" | plutil -extract MountPoint raw - 2> /dev/null)"
        [ -n "$at" ] || { at="$F/volume"; mkdir -p "$at"; mount_msdos -o nodev,nosuid,noexec,nobrowse "/dev/$part" "$at" 2> /dev/null && own=1 || { rmdir "$at"; continue; }; }
        if [ -f "$at/pitaya-setup/wifi" ]; then
            (umask 077; cat "$at/pitaya-setup/wifi" > "$F/wifi.new") && cmp -s "$at/pitaya-setup/wifi" "$F/wifi.new" && sync && mv -f "$F/wifi.new" "$F/wifi" &&
                { dd if=/dev/zero of="$at/pitaya-setup/wifi" bs="$(stat -f %z "$F/wifi")" count=1 conv=notrunc 2> /dev/null; sync; rm -f "$at/pitaya-setup/wifi"; sync; }
        fi
        [ -z "$own" ] || { umount "$at" || umount -f "$at"; rmdir "$at"; }
        [ ! -e "$F/wifi" ] || return 0
    done
    return 1
}

[ -f "$F/list" ] || gone
secret || say "the key of the Wi-Fi network was not found"
# After the key has left the partition that everybody can read
[ ! -e "$M" ] || { say "set before: nothing is changed"; gone; }
until [ -e "$R/private/var/db/.AppleSetupDone" ] && who="$(person)" && [ -n "$who" ] && folder="$(home "$who")" && [ -d "$folder" ]; do sleep 5; done
try=$(($(cat "$F/tries" 2> /dev/null || echo 0) + 1)); echo "$try" > "$F/tries"; failed=
say "try $try of 3"

named() {
    local name host; name="$(value name)"; host="$(value host)"; [ -n "$name" ] || return 0
    # The same for all three, and then the one that people read
    pi do_hostname "$host" && scutil --set ComputerName "$name" && [ "$(scutil --get ComputerName)" = "$name" ]
}
# As the person, so that nothing of theirs belongs to root, and a link in their folder leads to nothing that they may not write themselves
keyed() {
    sudo -H -u "$who" /bin/bash -c 'umask 077; mkdir -p "$1/.ssh" && touch "$1/.ssh/authorized_keys" || exit 1
        f="$1/.ssh/authorized_keys"; grep -qxF -- "$2" "$f" || { [ ! -s "$f" ] || [ -z "$(tail -c 1 "$f")" ] || echo >> "$f"; printf "%s\n" "$2" >> "$f"; }; grep -qxF -- "$2" "$f"' - "$folder" "$(value key)"
}
# Passwords are off and the key is there before anybody can knock. If either fails, SSH stays off.
# A new macOS has no keys of its own yet: it makes them when somebody knocks for the first time, and without them sshd calls every configuration wrong
ssh_on() {
    case "$(value ssh)" in
    '') return 0;;
    password) ;;
    key) printf '%s\n' '# From pitayaOS Installer: only with a key. Without this file, passwords work too.' 'PasswordAuthentication no' 'KbdInteractiveAuthentication no' > "$C.new" && mv -f "$C.new" "$C" && ssh-keygen -A && sshd -t && keyed || { rm -f "$C.new"; return 1; };;
    *) return 1;;
    esac
    pi do_ssh 0 && [ "$(pi get_ssh)" = 0 ]
}
# raspi-config also switches off that macOS sets the zone by the place
zoned() { local zone; zone="$(value zone)"; [ -z "$zone" ] || pi do_change_timezone "$zone"; }
# Whoever has joined a network by hand has chosen, and is left alone
wifi_on() {
    local dev; [ "$(value wifi)" = on ] || return 0; [ -s "$F/wifi" ] || return 1
    dev="$(networksetup -listallhardwareports | awk '/^Hardware Port: Wi-Fi$/ { getline; print $2 }')"
    [ -z "$dev" ] || [ -z "$(ipconfig getifaddr "$dev" 2> /dev/null)" ] || { say "Wi-Fi is joined already"; return 0; }
    /bin/bash "$F/join-wifi.sh" "$F/wifi"
    # Its own line above says why. A network that it has kept is a known one at the next try
    case $? in 0) return 0;; 3) : > "$F/kept"; say "macOS keeps the network, but has not joined it";; 4) if [ -e "$F/kept" ]; then say "macOS keeps the network, but has not joined it"; else say "not joined, and the network that macOS knew is unchanged"; fi;; 5) say "joined, but macOS has not kept the network for every account";; *) say "macOS has not kept the network";; esac; return 1
}
screen_on() { [ "$(value screen)" = on ] || return 0; pi do_vnc 0 && [ "$(pi get_vnc)" = 0 ]; }

for part in "named the computer's name" "zoned the time zone" "ssh_on SSH" "screen_on Screen Sharing" "wifi_on Wi-Fi"; do
    if "${part%% *}"; then say "right: ${part#* }"; else say "FAILED: ${part#* }"; failed=1; fi
done
[ -n "$failed" ] || { say "done"; finished; }
[ "$try" -lt 3 ] || { say "no more tries: set it in System Settings$([ ! -e "$C" ] || echo ". SSH takes no passwords as long as /etc/ssh/sshd_config.d/010-pitayaOS.conf is there")"; finished; }
say "again at the next start"
