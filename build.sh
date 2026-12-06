#!/bin/bash
set -e
cd "$(dirname "$0")"

# 挑一個「編譯器吃得下」的 SDK。
# 有些 Command Line Tools 的預設 SDK 比編譯器新 → 直接編會說
# 「this SDK is not supported by the compiler」。所以先試預設，失敗就往下找。
probe_sdk() {
  local sdk="$1"
  [ -d "$sdk" ] || return 1
  local tmp
  tmp=$(mktemp -t sdkprobe)
  echo 'print("ok")' > "$tmp.swift"
  swiftc -sdk "$sdk" -o "$tmp" "$tmp.swift" >/dev/null 2>&1
  local rc=$?
  rm -f "$tmp" "$tmp.swift"
  return $rc
}

SDK=$(xcrun --show-sdk-path 2>/dev/null || true)
if ! probe_sdk "$SDK"; then
  for cand in $(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX*.sdk 2>/dev/null | sort -Vr); do
    if probe_sdk "$cand"; then SDK="$cand"; break; fi
  done
fi

swiftc -O -parse-as-library -sdk "$SDK" -o MeetingCaptionSoniox Sources/*.swift -framework AppKit -framework AVFoundation -framework Foundation
mkdir -p MeetingCaptionSoniox.app/Contents/MacOS
cp MeetingCaptionSoniox MeetingCaptionSoniox.app/Contents/MacOS/
cp Info.plist MeetingCaptionSoniox.app/Contents/ 2>/dev/null || true
# App 圖示（由 tools/make_icon.swift 產生，已 commit 在 repo 根目錄）
if [ -f AppIcon.icns ]; then
  mkdir -p MeetingCaptionSoniox.app/Contents/Resources
  cp AppIcon.icns MeetingCaptionSoniox.app/Contents/Resources/
fi
# adhoc 簽章：每次重編後 macOS 可能要求重新授權麥克風
codesign --force --sign - MeetingCaptionSoniox.app 2>/dev/null || true
echo "built: $(pwd)/MeetingCaptionSoniox.app（SDK: $(basename "${SDK:-default}")）"

# ./build.sh --install —— 順便裝到 /Applications。
# 避免「改了沒生效」：實際執行的常常是 /Applications 裡的舊副本。
if [ "${1:-}" = "--install" ]; then
  if [ -d /Applications/MeetingCaptionSoniox.app ]; then
    rsync -a --delete MeetingCaptionSoniox.app/ /Applications/MeetingCaptionSoniox.app/
    echo "installed: /Applications/MeetingCaptionSoniox.app"
  else
    echo "（/Applications 沒有舊的副本，未安裝；要裝請手動拖進去）"
  fi
fi