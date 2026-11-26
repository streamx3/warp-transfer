#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# Stops the isolated test instance started by linux-test-instance.sh.
pkill -u "$USER" -x warpinator; pkill -u "$USER" -f "warpinator-launch.py"; pkill -u "$USER" -x broadwayd
sleep 1; pgrep -a -u "$USER" -f "warpinator|broadwayd" || echo stopped
