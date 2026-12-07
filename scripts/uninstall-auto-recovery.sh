#!/bin/zsh
# 家长维护用，在家长的管理员账户里运行。平时孩子端用家长设置的退出密码退出即可（issue #19）。
# 不写账户名：停止所有账户里的小灯塔，并移除自动恢复：
#   curl -fsSL https://raw.githubusercontent.com/lukeliu95/little-beacon/main/scripts/uninstall-auto-recovery.sh | zsh
# 写上账户名：只取消保护这个账户，其他受保护的账户不变：
#   curl -fsSL https://raw.githubusercontent.com/lukeliu95/little-beacon/main/scripts/uninstall-auto-recovery.sh | zsh -s -- 账户名
set -uo pipefail

LABEL="app.littlebeacon.mac"
PLIST="/Library/LaunchAgents/$LABEL.plist"
GUARD_LIST="/Library/Application Support/LittleBeacon/guarded-users"
TARGET_USER="${1:-}"

fail() {
  echo "没有完成：$1" >&2
  exit 1
}

echo "需要输入这台 Mac 的管理员密码（输入时不显示字符）。"
sudo -v || fail "管理员密码没有通过。"

if [[ -n "$TARGET_USER" ]]; then
  # The account may already be deleted; it can still come off the list.
  TARGET_UID=$(id -u "$TARGET_USER" 2>/dev/null)
  REMAINING=$( [[ -f "$GUARD_LIST" ]] && grep -vx "$TARGET_USER" "$GUARD_LIST" )
  if [[ -n "$REMAINING" ]]; then
    TEMP_LIST="$(mktemp)"
    trap 'rm -f "$TEMP_LIST"' EXIT
    print -r -- "$REMAINING" > "$TEMP_LIST"
    sudo install -o root -g wheel -m 644 "$TEMP_LIST" "$GUARD_LIST" || fail "没能写入 $GUARD_LIST。"
    [[ -n "$TARGET_UID" ]] && sudo launchctl bootout "gui/$TARGET_UID/$LABEL" 2>/dev/null
    echo "已取消保护“$TARGET_USER”。仍受保护的账户：$(paste -sd ' ' "$GUARD_LIST")"
    exit 0
  fi
  # The only protected account, or a Mac set up before the list existed: remove everything.
fi

# Every logged-in account may be running launchd's copy.
for uid in $(ps -axo uid=,comm= | awk '$2 ~ /loginwindow$/ { print $1 }' | sort -u); do
  sudo launchctl bootout "gui/$uid/$LABEL" 2>/dev/null
done
sudo rm -f "$PLIST" "$GUARD_LIST" || fail "没能删除 $PLIST。"

echo "已停止小灯塔并移除自动恢复。重新运行 install-auto-recovery.sh 可以恢复。"
