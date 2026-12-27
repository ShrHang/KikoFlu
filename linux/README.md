# KikoFlu for Linux

解压后在包含 `KikoFlu` 的目录中运行 `./KikoFlu`。从源码构建时，该目录为 `build/linux/<架构>/release/bundle/`。请将可执行文件、`data/` 和 `lib/` 保留在一起。

## 运行依赖

| 用途 | 所需组件 |
| --- | --- |
| 启动和存储 | GTK 3、SQLite 3 共享库、`xdg-user-dirs` 提供的 `xdg-user-dir` |
| 播放 | libmpv 共享库和可用的音频输出 |
| 选择文件或目录 | `which` 和 qarma、KDialog、Zenity 中的任意一个 |
| 用外部程序打开文件 | `xdg-utils` 提供的 `xdg-open` 和对应文件类型的默认应用 |
| 菜单图标 | hicolor 图标主题和 SVG 支持 |

## 添加到当前用户的应用菜单

先将解压目录放到固定位置，确认桌面会话的 `PATH` 包含 `$HOME/.local/bin`。在解压目录中执行以下命令。已通过发行版安装 KikoFlu 的用户可直接使用软件包提供的菜单入口。

```sh
data_home=${XDG_DATA_HOME:-"$HOME/.local/share"}
mkdir -p "$HOME/.local/bin"
ln -s "$PWD/KikoFlu" "$HOME/.local/bin/kikoflu"
install -Dm644 share/applications/com.meteor.kikoflu.desktop \
  "$data_home/applications/com.meteor.kikoflu.desktop"
install -Dm644 share/icons/hicolor/scalable/apps/com.meteor.kikoflu.svg \
  "$data_home/icons/hicolor/scalable/apps/com.meteor.kikoflu.svg"
```

菜单通过 `kikoflu` 启动播放器。移动解压目录后，需要更新符号链接。卸载时移除上述链接、桌面文件和图标即可。

发行版打包时，保留 `share/` 下的相对路径，并在可执行文件搜索路径中提供 `kikoflu` 命令。可用 `desktop-file-validate share/applications/com.meteor.kikoflu.desktop` 检查桌面文件。
