#!/bin/sh
set -eu
cd "$(dirname "$0")"
xcrun --sdk iphoneos clang \
  -arch arm64 -miphoneos-version-min=15.0 -dynamiclib \
  -fobjc-arc -fblocks -O2 -Wall -Wextra -Wno-unused-parameter \
  -framework Foundation -framework UIKit -framework CoreGraphics -framework QuartzCore -framework Metal \
  -install_name @rpath/SimpleFPS.dylib \
  SimpleFPS.m -o SimpleFPS.dylib
