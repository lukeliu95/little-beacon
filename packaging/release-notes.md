## 下载哪个文件

- **第一次安装：下载 `LittleBeacon-macOS.dmg`**。打开后把“小灯塔”拖进“应用程序”，里面的“安装说明.txt”写了每一步。
- 已经装过的 Mac 不用下载，小灯塔会自己更新（`LittleBeacon-macOS.zip` 和 `appcast.xml` 是给自动更新用的）。

## 第一次打开会被系统拦下

小灯塔没有经过 Apple 公证。第一次打开时点“完成”，然后到“系统设置 → 隐私与安全性”，在“安全性”下面点“仍要打开”，输入这台 Mac 的密码。每台 Mac 只做一次。

## 孩子的 Mac

孩子用普通账户，配对、设好退出密码后，在家长的管理员账户里运行（把最后换成孩子账户的短名称）：

```bash
curl -fsSL https://raw.githubusercontent.com/lukeliu95/little-beacon/main/scripts/install-auto-recovery.sh | zsh -s -- 孩子的账户名
```
