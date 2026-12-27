#!/usr/bin/env bash
# Builds a flashable Raspberry Pi t3os image (microSD, USB SSD, NVMe, CM4/CM5 eMMC).
# Supports all 64-bit Raspberry Pi models: Pi 3B, 3B+, 3A+, Zero 2 W, Pi 2B v1.2,
# Pi 4B, Pi 400, CM4/CM4S, Pi 5, Pi 500, Pi 500+, CM5.
#
#   T3OS_CONFIG=~/.config/t3os/build.env stick/build-pi.sh
#   stick/build-pi.sh fetch
set -euo pipefail
exec env T3OS_TARGET=pi "$(cd "$(dirname "$0")" && pwd)/build.sh" "$@"
