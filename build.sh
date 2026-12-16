#!/bin/zsh
# yobu.app を ./build に作る(Xcode なし、Command Line Tools だけで足りる)。
# 署名: "Apple Development" の証明書があればそれを使う。作り直してもマイクの許可が残る。
# 無ければその場限りの署名になり、作り直すたびに macOS が許可を聞き直す。
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release 2>&1 | tail -15
APP=build/yobu.app
mkdir -p "$APP/Contents/MacOS"
cp .build/release/yobu "$APP/Contents/MacOS/yobu"
cp Resources/Info.plist "$APP/Contents/Info.plist"

SIGN_ID="${SIGN_ID:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development:/ {print $2; exit}')}"
if [[ -n "$SIGN_ID" ]]; then
  codesign --force --sign "$SIGN_ID" --identifier local.yobu "$APP"
  echo "署名: $SIGN_ID"
else
  codesign --force --sign - --identifier local.yobu "$APP"
  echo "注意: その場限りの署名。作り直すたびにマイクの許可を聞かれる"
fi
echo "できた: $APP"

# 常駐しているなら新しいものに入れ替える
if launchctl print "gui/$UID/com.yobu.app" >/dev/null 2>&1; then
  launchctl kickstart -k "gui/$UID/com.yobu.app"
  echo "常駐を再起動した"
fi
