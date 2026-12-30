#!/bin/bash
# สร้าง PresentRecorder.app ในโฟลเดอร์นี้
#   ./build.sh                        build ปกติ
#   AUTOTEST=1 ./build.sh             build สำหรับทดสอบ (รับ --autotest <วินาที>)
set -euo pipefail
cd "$(dirname "$0")"

APP="PresentRecorder.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"

FLAGS=()
[[ "${AUTOTEST:-}" == "1" ]] && FLAGS+=(-D AUTOTEST)

swiftc -O -target "$(uname -m)-apple-macosx15.0" -swift-version 5 \
    ${FLAGS[@]+"${FLAGS[@]}"} Sources/*.swift -o "$APP/Contents/MacOS/PresentRecorder"

# เซ็นด้วยใบรับรอง Apple Development ถ้ามี macOS จะจำสิทธิ์ที่อนุญาตไว้แม้ build ใหม่
IDENTITY="$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')"
codesign --force --sign "${IDENTITY:--}" "$APP"
echo "สร้างเสร็จ: $(pwd)/$APP"
