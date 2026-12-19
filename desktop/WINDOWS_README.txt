ScreenBridge 使用与升级说明 / Read me before upgrading
======================================================

一、这是什么 / What is this
绿色免安装版，解压即可运行，无需安装。
Portable app. Just unzip and run screenbridge_mobile.exe. No install needed.
注：这是普通版，数据存在系统用户目录。想让数据跟着程序文件夹走，
请下载带 portable 字样的便携包（内含 portable.txt 标记），
或在本目录新建一个空的 portable.txt，数据即改存同目录 portable-data 文件夹
（全新数据，不自动迁移旧配置）。
Note: this is the regular edition; data lives in your Windows user
folder. For data that travels with the app folder, use the portable
zip (contains a portable.txt marker), or create an empty portable.txt
next to the exe — data then goes to a portable-data folder beside it
(fresh start, old settings are not migrated automatically).

二、首次运行 / First run
Windows 可能弹出 SmartScreen 或 Defender 警告（因为程序未签名）。
点「更多信息」→「仍要运行」即可。这是正常现象，不是病毒。
Windows may show a SmartScreen warning (app is unsigned).
Click "More info" -> "Run anyway". This is normal, not a virus.

三、升级方法（重要）/ How to upgrade (IMPORTANT)
这是绿色版，配置、授权、地址历史都存在「用户目录」，不在程序目录里。
升级时：下载新版 → 解压 → 把新版的文件覆盖到你现在的同一个文件夹即可。
你的设置和授权会自动保留，不需要重新激活。
This is a portable app. Your settings/license/history are stored in your user folder, not next to the exe.
To upgrade: download the new version, unzip, and copy the files OVER your existing folder.
Your settings and license are kept automatically. No need to re-activate.

注意：不要解压到一个全新目录就删掉旧目录——那样看起来像"重装"，虽然配置还在用户目录，但容易混淆。务必覆盖同一文件夹。
Do NOT unzip into a brand-new folder and delete the old one — that looks like a fresh install. Always overwrite the same folder.

四、首次运行需要 JDK 21 / Needs JDK 21 on first run
本工具用 ADB 连接电视，需要本机装 JDK 21（设置 JAVA_HOME）。
This tool uses ADB and needs JDK 21 installed (set JAVA_HOME).

五、客服 / Support
付款或激活遇到问题：admin@lnjianlong.com
Payment or activation issues: admin@lnjianlong.com
