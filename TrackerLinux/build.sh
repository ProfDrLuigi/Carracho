#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
mkdir -p .build/linux
CC=${CC:-cc}
EXTRA_CFLAGS=${EXTRA_CFLAGS:-}
CFLAGS="$(pkg-config --cflags libcrypto)"
LIBS="$(pkg-config --libs libcrypto)"
"$CC" -std=c11 -O2 -Wall -Wextra -Wpedantic $EXTRA_CFLAGS -Wno-deprecated-declarations -pthread $CFLAGS \
  TrackerLinux/main.c ServerLinux/carracho_protocol.c \
  $LIBS -o .build/linux/carracho-tracker
printf 'built %s\n' "$ROOT/.build/linux/carracho-tracker"
