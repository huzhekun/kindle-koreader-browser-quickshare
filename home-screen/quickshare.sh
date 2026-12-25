#!/bin/sh
# Name: Quick Share
# Author: kindle-quickshare
# DontUseFBInk

# Opens KOReader with the Quick Share overlay showing.
mkdir -p /var/tmp/quickshare && : > /var/tmp/quickshare/open
/mnt/us/koreader/koreader.sh --kual --asap
