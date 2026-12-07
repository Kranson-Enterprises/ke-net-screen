#!/bin/bash
# netmanager-info.sh: show a NetworkManager connection's settings and the boot config.txt.
#
# Usage: netmanager-info.sh [CONNECTION]
#   CONNECTION  a name from `nmcli connection show`; default: the first active wired
#               (802-3-ethernet) connection
set -uo pipefail

conn=${1:-$(nmcli -t -f NAME,TYPE connection show --active 2>/dev/null \
    | awk -F: '$2 == "802-3-ethernet" { print $1; exit }')}
if [[ -z $conn ]]; then
    echo "netmanager-info: no active wired connection; name one: $(basename "$0") CONNECTION" >&2
    exit 1
fi

echo "NetworkManager connection details for $conn:"
nmcli -p connection show "$conn" || exit 1

echo
echo "Contents of /boot/firmware/config.txt:"
cat /boot/firmware/config.txt
