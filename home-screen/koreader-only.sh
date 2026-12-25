#!/bin/sh
# Name: KOReader (no framework)
# Author: kindle-quickshare
# DontUseFBInk

# Closes the Kindle's own interface to free memory, then starts KOReader.
# KOReader's script brings the interface back when you exit.
# setsid: stopping the interface must not stop this as well.
setsid /mnt/us/koreader/koreader.sh --kual --framework_stop >/dev/null 2>&1 </dev/null &
