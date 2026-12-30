# Glade

Glade 是一款 macOS 菜单栏工具，用于查看开发项目和构建缓存占用，并清理符合条件的可重建文件。受保护区域可查看 Codex 和 Gemini CLI 会话文件的已分配空间。

- 构建并验证应用签名与配置：`/bin/bash build.sh`
- 本机试用：打开 `Build/Glade.app`
- 在指定外接屏幕调试：`open -g -n Build/Glade.app --args --debug-display="显示器名称"`
- 菜单栏面板的「项目占用」会发现常用开发目录里的 Git 项目，点项目或目录查看下一层。列表可补查其他目录。读到受支持的 Gradle 构建声明时，项目根会单列 Gradle Home、项目内缓存和共享只读依赖。
- 默认 Gradle Home 下 `~/.gradle/caches/build-cache-1` 内经过检查的构建缓存文件，以及符合条件的 Xcode 编译中间文件，可通过底栏主按钮移入 macOS 废纸篓。清理记录可原位恢复，已有同名文件时会跳过。清空废纸篓后无法恢复。Gradle 项目内缓存与共享依赖仅供查看。
- 命令行项目盘点：`Build/Glade.app/Contents/MacOS/Glade --project-usage "/path/to/project" "子目录名"`，可省略子目录。
- 「项目占用」可浏览任意可读的本地项目目录。重新盘点会比较上一次完整结果，展示项目变化和主要增长目录。只读建议说明哪些是可重建候选、哪些需要核对、哪些应保留。
- 机器可读报告：`Build/Glade.app/Contents/MacOS/Glade --project-space "/path/to/project" [上一份报告.json]`。报告写到标准输出，包含分配空间、扫描完整性和只读建议。传入同一项目上一份完整报告可比较增长。
- 首页按勾选的类别显示 Xcode 编译产物、Apple 模拟器运行时和 Android 系统镜像的保留建议。符合条件的 Xcode 编译文件可勾选后使用底栏主按钮移到废纸篓，并从清理记录恢复。Apple 模拟器运行时默认不选。展开后可手动选择多个运行时，包括最后一个。Glade 仅在 Apple 目录列出同一构建和架构、设备已关机、系统预演仅匹配指定映像且未检测到 Xcode 构建时允许确认移除。移除通过 simctl 按 UUID 逐个执行，不删除设备数据，无法从清理记录恢复。再使用需要通过 Xcode 重新下载，目录收录不保证未来仍可下载。命令 `Build/Glade.app/Contents/MacOS/Glade --development-cleanup` 只读取清单。
- Android 镜像没有已知 AVD 引用且安装内容与官方同修订版归档一致时，可以先准备恢复归档。仅当所属 SDK 有可核实的 SDK Manager，才可勾选并通过底栏独立确认卸载。卸载前先保存并验证持久恢复副本，之后可从「清理记录」恢复，不覆盖新安装的同名镜像。保留恢复副本期间不会释放全部占用。
- Apple 运行时盘点检查默认设备集、已知的 Xcode 预览与测试设备集。通过环境变量 `GLADE_SIMULATOR_DEVICE_SETS` 可额外提供现有自定义设备集的绝对路径，多个路径用换行分隔。路径或设备集清单无法核实时，相关运行时继续保留。
- 命令行只读扫描：`Build/Glade.app/Contents/MacOS/Glade --scan`
- 「更多操作 → 设置」提供 Dock 图标、登录启动和界面语言选项。登录启动初始关闭，语言默认跟随系统。「关于 Glade」显示版本。
