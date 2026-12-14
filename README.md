# Steam 输入法切换器

Steam 游戏启动或全部退出时，自动切换到所选输入法。可为每款已安装游戏启用或关闭规则；Wallpaper Engine 默认关闭。配置保存在 steam-ime-game-rules.json。

## 环境要求

- Windows 10/11
- Windows PowerShell 5.1
- Steam
- 已安装微软拼音和豆包输入法

程序通过 Steam 的游戏进程日志识别游戏，Steam 安装目录优先从 Windows 注册表读取；也可设置 STEAM_PATH 环境变量指定目录。输入法 TSF 配置已在微软拼音和豆包输入法环境中验证；其他安装环境可能需要调整脚本中的 profile IDs。

## 运行

将 steam-ime-switcher.ps1、steam-ime-launcher.ps1 和 steam-ime-switcher.ico 放在同一目录。直接运行监听器：

    powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\steam-ime-switcher.ps1

托盘图标默认隐藏。再次运行 steam-ime-launcher.ps1 可显示图标；右键图标打开“游戏规则”窗口。

需要登录时自动启动时，可在 Windows 任务计划程序中创建“用户登录时”触发的任务，操作程序设为 powershell.exe，参数设为：

    -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "完整路径\steam-ime-launcher.ps1"

## 检查

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\state-machine-smoke.ps1
    powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\tests\ui-theme-smoke.ps1

运行时规则文件和日志应保留在本机，不要提交到仓库。
