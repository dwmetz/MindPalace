#!/bin/bash
pkill -x MindPalaceApp 2>/dev/null
sleep 0.5
open "$HOME/Applications/MindPalace.app"
echo "MindPalace started (logs: Console.app → filter 'MindPalaceApp')"
