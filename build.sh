#!/bin/bash
# 在 Linux 上用 theos 的精简 iPhoneOS SDK 交叉编译 SMSForward（无需 Mac / Xcode）
# 依赖: clang (含 lld: ld64.lld)、ldid、以及 iPhoneOS15.6.sdk
#   SDK: https://github.com/theos/sdks/releases (iPhoneOS15.6.sdk.tar.xz)
#   ldid: https://github.com/ProcursusTeam/ldid (make 即可)
set -euo pipefail
cd "$(dirname "$0")"

SDK="${IOS_SDK:-/tmp/sdk/iPhoneOS15.6.sdk}"
LDID="${LDID:-ldid}"
TARGET="arm64-apple-ios15.0"

SOURCES=(Common.m SMSStore.m SMTPClient.m ForwardEngine.m UI.m main.m)
OBJECTS=()

for src in "${SOURCES[@]}"; do
  obj="${src%.m}.o"
  clang -target "$TARGET" -isysroot "$SDK" -I. -fobjc-arc -O2 -fblocks -c "$src" -o "$obj"
  OBJECTS+=("$obj")
done

clang -target "$TARGET" -isysroot "$SDK" -fuse-ld=lld -Wl,-dead_strip \
      "${OBJECTS[@]}" \
      -framework UIKit -framework Foundation -framework CFNetwork -lsqlite3 -o SMSForward

# 写入 entitlements 并伪签名；TrollStore 安装时会保留这些 entitlements
"$LDID" -Icom.local.smsforward -Sentitlements.plist SMSForward

rm -rf out && mkdir -p out/Payload/SMSForward.app
cp SMSForward Info.plist AppIcon60x60@2x.png AppIcon60x60@3x.png out/Payload/SMSForward.app/ 2>/dev/null || true
printf 'APPL????' > out/Payload/SMSForward.app/PkgInfo
(cd out && zip -qry SMSForward.ipa Payload)
echo "done: out/SMSForward.ipa"

# 清理中间编译产物
rm -f "${OBJECTS[@]}" SMSForward
