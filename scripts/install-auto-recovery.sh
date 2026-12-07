#!/bin/zsh
# 只在孩子的 Mac 上运行。由家长在自己的管理员账户里运行，最后写上要保护的孩子账户名（ADR-0016、issue #19）：
#   curl -fsSL https://raw.githubusercontent.com/lukeliu95/little-beacon/main/scripts/install-auto-recovery.sh | zsh -s -- 孩子的账户名
# 不写账户名时，保护当前登录的这个账户（孩子自己用管理员账户时的旧用法）。
# 受保护的账户里，小灯塔被结束或崩溃后 5 秒左右自动重新启动；输对家长设的退出密码退出的那次除外。
# 没被保护的账户（比如家长自己的）里，小灯塔不会自动启动。
set -uo pipefail

LABEL="app.littlebeacon.mac"
APP="/Applications/小灯塔.app"
PLIST="/Library/LaunchAgents/$LABEL.plist"
GUARD_DIR="/Library/Application Support/LittleBeacon"
GUARD_LIST="$GUARD_DIR/guarded-users"
COMMAND_HINT="curl -fsSL https://raw.githubusercontent.com/lukeliu95/little-beacon/main/scripts/install-auto-recovery.sh | zsh -s -- 孩子的账户名"
# 0.10.0 froze for about a minute when launchd started it; 0.11.0 fixed that. Before 0.13.0 the app
# ignored the list of protected accounts and ran in every account.
MINIMUM_BUILD=13000

fail() {
  echo "没有装好：$1" >&2
  exit 1
}

is_admin() {
  id -Gn "$1" 2>/dev/null | tr ' ' '\n' | grep -qx admin
}

list_accounts() {
  local name
  dscl . -list /Users UniqueID | awk '$2 >= 501 { print $1 }' | while read -r name; do
    if is_admin "$name"; then echo "  $name（管理员）"; else echo "  $name（普通账户）"; fi
  done
}

TARGET_USER="${1:-$USER}"
TARGET_UID=$(id -u "$TARGET_USER" 2>/dev/null) \
  || fail "这台 Mac 上没有叫“$TARGET_USER”的账户。这台 Mac 上的账户有：
$(list_accounts)"
DOMAIN="gui/$TARGET_UID"
SERVICE="$DOMAIN/$LABEL"

# Another account's session belongs to root; the target's own session does not need it.
as_target() {
  if (( TARGET_UID == UID )); then "$@"; else sudo "$@"; fi
}

running_pid() {
  as_target launchctl print "$SERVICE" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3; exit }'
}

# Waits up to $1 seconds for launchd to report a running copy other than $2.
wait_for_new_pid() {
  local limit=$1 old=$2 pid tenth
  for tenth in {1..$((limit * 10))}; do
    pid=$(running_pid)
    if [[ -n "$pid" && "$pid" != "$old" ]]; then
      echo "$pid $tenth"
      return 0
    fi
    sleep 0.1
  done
  return 1
}

[[ -d "$APP" ]] || fail "“应用程序”里没有小灯塔.app。请先把小灯塔拖进“应用程序”，再运行这条命令。"
BUILD=$(plutil -extract CFBundleVersion raw "$APP/Contents/Info.plist" 2>/dev/null || echo 0)
(( BUILD >= MINIMUM_BUILD )) || fail "这台 Mac 上的小灯塔太旧（构建号 $BUILD），请先升级到 0.13.0 或更新的版本（在小灯塔菜单里“检查更新”，或从 GitHub 下载）。"
is_admin "$USER" || fail "现在登录的“$USER”是普通账户，没有权限安装。请切换到家长的管理员账户，再运行：
  $COMMAND_HINT"

echo "需要输入这台 Mac 的管理员密码（输入时不显示字符）。"
sudo -v || fail "管理员密码没有通过。"

TARGET_HOME=$(dscl . -read "/Users/$TARGET_USER" NFSHomeDirectory 2>/dev/null | awk '{ print $2 }')
STATE="$TARGET_HOME/Library/Application Support/LittleBeacon/state.json"
if as_target grep -Eq '"role" *: *"parent"' "$STATE" 2>/dev/null; then
  fail "“$TARGET_USER”里的小灯塔是家长端。自动恢复只保护孩子用的账户，否则家长端会关不掉。"
fi

if is_admin "$TARGET_USER"; then
  echo "注意：“$TARGET_USER”是管理员账户。孩子知道这个账户的密码，就能绕过小灯塔。"
  echo "建议在“系统设置 → 用户与群组”里把孩子的账户改成普通账户，再在家长的管理员账户里运行："
  echo "  $COMMAND_HINT"
fi

TEMP_PLIST="$(mktemp)"
TEMP_LIST="$(mktemp)"
trap 'rm -f "$TEMP_PLIST" "$TEMP_LIST"' EXIT
# Keep this copy identical to packaging/launch-agent.plist; a test compares the two.
cat > "$TEMP_PLIST" <<'PLIST_END'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>app.littlebeacon.mac</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Applications/小灯塔.app/Contents/MacOS/LittleBeacon</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>5</integer>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
</dict>
</plist>
PLIST_END
plutil -lint -s "$TEMP_PLIST" || fail "后台服务配置文件有问题。"

# The app reads this list: launchd starts it in every account, and it leaves the ones not listed.
{ [[ -f "$GUARD_LIST" ]] && cat "$GUARD_LIST"; echo "$TARGET_USER"; } | awk 'NF && !seen[$0]++' > "$TEMP_LIST"
sudo mkdir -p "$GUARD_DIR" && sudo chown root:wheel "$GUARD_DIR" && sudo chmod 755 "$GUARD_DIR" \
  || fail "没能创建 $GUARD_DIR。"
sudo install -o root -g wheel -m 644 "$TEMP_LIST" "$GUARD_LIST" || fail "没能写入 $GUARD_LIST。"
sudo install -o root -g wheel -m 644 "$TEMP_PLIST" "$PLIST" || fail "没能写入 $PLIST。"
echo "受保护的账户：$(paste -sd ' ' "$GUARD_LIST")"

# This account is not the child's: stop the copy launchd may already be running here.
if (( TARGET_UID != UID )) && ! grep -qx "$USER" "$GUARD_LIST"; then
  launchctl bootout "gui/$UID/$LABEL" 2>/dev/null
fi

if ! as_target launchctl print "$DOMAIN" >/dev/null 2>&1; then
  echo "完成：已保护账户“$TARGET_USER”。它现在没有登录；下次登录时小灯塔会自动启动，被结束后 5 秒内自动恢复，输对家长设的退出密码才能退出。"
  exit 0
fi

# Enable first: a job that was ever disabled refuses to bootstrap.
as_target launchctl enable "$SERVICE" 2>/dev/null
if as_target launchctl print "$SERVICE" >/dev/null 2>&1; then
  as_target launchctl bootout "$SERVICE" 2>/dev/null
  # bootout returns before the old job is gone; bootstrapping too early fails.
  for _ in {1..50}; do
    as_target launchctl print "$SERVICE" >/dev/null 2>&1 || break
    sleep 0.2
  done
fi

if ! BOOTSTRAP_ERROR=$(as_target launchctl bootstrap "$DOMAIN" "$PLIST" 2>&1); then
  sleep 2
  BOOTSTRAP_ERROR=$(as_target launchctl bootstrap "$DOMAIN" "$PLIST" 2>&1) \
    || fail "系统没有接受后台服务（$BOOTSTRAP_ERROR）。"
fi

FIRST=$(wait_for_new_pid 15 "") || fail "后台服务已注册，但小灯塔没有在“$TARGET_USER”里启动起来。请把这段输出发给开发者。"
FIRST_PID=${FIRST%% *}
echo "小灯塔已在“$TARGET_USER”里由后台服务启动。"

echo "正在测试：结束小灯塔，看它会不会自己回来…"
sleep 3
as_target kill -9 "$FIRST_PID" 2>/dev/null
if SECOND=$(wait_for_new_pid 15 "$FIRST_PID"); then
  TENTHS=${SECOND##* }
  printf '测试通过：结束后 %d.%d 秒自动恢复。\n' $((TENTHS / 10)) $((TENTHS % 10))
else
  fail "小灯塔被结束后 15 秒内没有回来。请把这段输出和下面的状态发给开发者：
$(as_target launchctl print "$SERVICE" 2>&1 | grep -E 'state|pid|last exit|runs|throttle' | head -10)"
fi

echo "完成：已保护账户“$TARGET_USER”。小灯塔在这个账户里登录时启动，被结束后 5 秒内自动恢复，输对家长设的退出密码才能退出。其他账户不受影响。"
