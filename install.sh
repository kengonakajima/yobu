#!/bin/zsh
# yobu を launchd に登録して常駐させ、CLI を ~/.local/bin に置く。
# やめるとき: launchctl bootout gui/$UID/com.yobu.app
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$PWD"
[[ -x build/yobu.app/Contents/MacOS/yobu ]] || ./build.sh

mkdir -p ~/Library/Logs/yobu ~/.local/bin
ln -sf "$ROOT/bin/yobu" ~/.local/bin/yobu
ln -sf "$ROOT/bin/yobu-say" ~/.local/bin/yobu-say

PLIST=~/Library/LaunchAgents/com.yobu.app.plist
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>com.yobu.app</string>
    <key>ProgramArguments</key>
    <array><string>$ROOT/build/yobu.app/Contents/MacOS/yobu</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
    <key>ProcessType</key><string>Interactive</string>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>StandardOutPath</key><string>$HOME/Library/Logs/yobu/stdout.log</string>
    <key>StandardErrorPath</key><string>$HOME/Library/Logs/yobu/stderr.log</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$UID/com.yobu.app" 2>/dev/null || true
launchctl bootstrap "gui/$UID" "$PLIST"
echo "常駐を始めた(com.yobu.app)。試す: yobu -f テスト 'きこえますか'"
