ScreenBridge 便携版说明 / Portable edition — read me
====================================================

一、这是什么 / What this is
这是便携（绿色）版：解压即可运行，无需安装。exe 同目录的
portable.txt 是便携标记——有它，所有数据（配置、历史、收藏、
授权文件、下载/录制默认保存位置）都存在 exe 同目录的
portable-data 文件夹里，不写系统用户目录。整个文件夹拷到
U盘/另一台电脑，数据跟着走。
This is the portable edition: unzip and run, no install. The
portable.txt file next to the exe is the portable marker — with
it, all data (settings, history, favorites, license file, default
download/recording folder) lives in the portable-data folder next
to the exe, not in your Windows user folder. Copy the whole
folder anywhere and your data comes with it.

二、首次运行 / First run
Windows 可能弹出 SmartScreen 或 Defender 警告（程序未签名）。
点「更多信息」→「仍要运行」即可。这是正常现象，不是病毒。
Windows may show a SmartScreen warning (the app is unsigned).
Click "More info" -> "Run anyway". This is normal, not a virus.

三、放哪里 / Where to put it
放在可写的文件夹里（如桌面、文档、U盘）。不要放进
C:\Program Files 等只读位置——写不进去时程序会回退到系统
目录并在首页提示，那样数据就不在这个文件夹里了。
Put it in a writable folder (Desktop, Documents, USB drive).
Do NOT put it in C:\Program Files or other read-only locations —
if the folder is not writable the app falls back to the system
folder and shows a notice on the home screen; your data would
then not be in this folder.

四、升级 / Upgrading
下载新版便携包 → 解压 → 把新版文件覆盖到现在这个文件夹即可。
portable.txt 和 portable-data 文件夹保留不动，设置与授权
自动保留，不需要重新激活。注意：不要删除 portable-data，
那就是你的全部数据。
Download the new portable zip, unzip, and copy the files OVER
this folder. Keep portable.txt and the portable-data folder as
they are; settings and license are preserved, no re-activation.
Do not delete portable-data — that folder is all your data.

五、和普通版的区别 / vs the regular edition
普通版没有 portable.txt，数据存在系统用户目录。便携版是
全新数据，不会自动搬运普通版的旧配置/授权；想带走旧数据，
把旧数据目录里的文件手动拷进 portable-data 即可（布局相同）。
删掉 portable.txt，程序即回到系统目录模式。
The regular edition has no portable.txt and stores data in your
Windows user folder. The portable edition starts fresh and does
not automatically migrate old settings/license; to carry them
over, copy the old data files into portable-data manually (same
layout). Delete portable.txt and the app returns to system-folder
mode.

六、授权 / License
授权文件随文件夹一起走；服务端设备校验规则不变，拷到别的
机器仍按设备规则判定。
The license file travels with the folder; server-side device
checks are unchanged and still apply on another machine.

七、首次运行需要 JDK 21 / Needs JDK 21 on first run
本工具用 ADB 连接电视，需要本机装 JDK 21（设置 JAVA_HOME）。
This tool uses ADB and needs JDK 21 installed (set JAVA_HOME).

八、客服 / Support
付款或激活遇到问题：admin@lnjianlong.com
Payment or activation issues: admin@lnjianlong.com
