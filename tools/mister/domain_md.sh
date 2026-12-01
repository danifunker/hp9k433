#!/bin/bash
# Bring the HP9K425 core on the MiSTer up to the Domain monitor's > prompt in
# service mode, through the misterkvms KVM (PS/2 keys, screenshots), then type
# the given MD commands, one per argument:
#
#   tools/mister/domain_md.sh [--mgl PATH] [--no-load] "di c" "ex calendar"
#
# Steps: load the MGL (the core comes up in HP mode: the EEPROM copy is
# reloaded), DOM + Return (Domain mode, reboots), OSD Advanced > Service
# switch On, Apply and reset, Return (MD's console select), then the commands.
# The OSD menu positions are those of HP9K425.sv's CONF_STR; each OSD page is
# saved as scratch/osd_*.png to check afterwards.  Assumes the Service switch
# is Off when the core loads (it is not saved by "Apply and reset").
set -u
MISTER=${MISTER:-192.168.99.92}
STREAM=${STREAM:-mkvm://127.0.0.1/MiSTer-SS1}
KVM=${KVM:-/c/Temp/mistercore/MiSTerKVMS/target/release/misterkvms-cli.exe}
KEY=${KEY:-$HOME/.ssh/mister_only}
MGL=/media/fat/games/HP9K425/domaininstall.mgl
LOAD=1
ROOT=$(cd "$(dirname "$0")/../.." && pwd)

while [ $# -gt 0 ]; do
	case "$1" in
	--mgl) MGL=$2; shift 2 ;;
	--no-load) LOAD=0; shift ;;
	*) break ;;
	esac
done

kvm() { "$KVM" --mister "$MISTER" --stream "$STREAM" "$@" >/dev/null 2>&1; }
k() { kvm key "$1"; sleep 0.3; }
shot() { kvm screenshot "$ROOT/scratch/$1.png"; }

if [ $LOAD = 1 ]; then
	ssh -i "$KEY" -o BatchMode=yes root@"$MISTER" "echo 'load_core $MGL' > /dev/MiSTer_cmd" || exit 1
	sleep 25
fi
kvm type DOM; k Return; sleep 3                 # Domain mode; the machine reboots
k F12; k Up; k Up; k Up; k Return               # OSD main page -> Advanced
shot osd_advanced
k Down; k Return                                # Service switch -> On
shot osd_switch
k Down; k Down; k Return; k Down                # past Domain year; back; main page, Apply and reset
shot osd_apply
k Return; sleep 14                              # reset; MD waits for a console key
k Return; sleep 3                               # Return on the Domain keyboard: > prompt
for c in "$@"; do
	kvm type "$c"; k Return; sleep 2
done
shot md_prompt
echo "done: screens in scratch/osd_*.png, scratch/md_prompt.png"
