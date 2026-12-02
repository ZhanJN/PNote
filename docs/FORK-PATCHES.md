# 第三方 fork 与补丁清单

PNote 的编辑器内核依赖两个被我们「整包放进仓库」的第三方包（`pubspec.yaml` 里用 `path:` 覆盖）。
放在仓库里是为了让构建可复现：上游一升级，我们只需要替换目录、重打下面的补丁，再跑一遍
`flutter analyze` 与 `flutter test`。

| 目录 | 上游 | 版本 | 为什么 fork |
|---|---|---|---|
| `third_party/appflowy_editor` | pub.dev `appflowy_editor` | 6.2.0 | 上游 `TableActions` 没有对外导出，手机表格操作栏要用它 |
| `third_party/keyboard_height_plugin` | pub.dev `keyboard_height_plugin` | 0.1.5 | 上游写死 `compileSdk 31`、`Dart <3.0`，与本项目的 AndroidX / Dart 3.14 冲突 |

> 说明：`third_party/appflowy_editor` 只保留运行所需的 `lib/`、`assets/`、`pubspec.yaml`、
> `CHANGELOG.md`、`LICENSE`、`README.md`（480 个文件）；上游的 `example/`、`test/`、
> `documentation/` 没有拷进来。

## appflowy_editor 6.2.0 改了什么

对照 `~/.pub-cache/hosted/pub.dev/appflowy_editor-6.2.0`，有 **3 个文件**不同：

### `lib/src/editor/block_component/table_block_component/table_block_component.dart`

文件顶部加了两行（一行 import、一行 export）：

```dart
import 'table_action.dart';
// PNote 1.65.3：把 TableActions 公开出去，手机工具条要用它做「加行 / 加列 / 删行 / 删列」。
// 只加一行 export，不改上游逻辑。
export 'table_action.dart' show TableActions;
```

原因：`TableActions.add/delete` 只在包内的 `table_view.dart` 里用，`lib/appflowy_editor.dart`
没有导出它；我们的 `lib/ui/notes/pnote_table_bar.dart` 需要在表格下方画按钮。

### lib/src/editor/block_component/image_block_component/resizable_image.dart

在图片区域最后加两个可见把手（1.66.1）：原来的左右 5px 拖拽条是透明的，鼠标
停在图片上时用户根本看不到可以拖。

`dart
if (widget.editable && onFocus) ...[
  _buildHandle(left: 3),
  _buildHandle(right: 3),
],

Widget _buildHandle({double? left, double? right}) {
  return Positioned(
    left: left,
    right: right,
    top: 0,
    bottom: 0,
    child: IgnorePointer(
      child: Center(
        child: Container(
          width: 6,
          height: 36,
          decoration: BoxDecoration(
            color: const Color(0x2E000000),
            borderRadius: BorderRadius.circular(3),
          ),
        ),
      ),
    ),
  );
}
`

IgnorePointer 是必须的：手势仍由原来的 5px 手势条接管，这里只画视觉。

### lib/src/editor/editor_component/service/selection/mobile_selection_service.dart

_onLongPressStartAndroid 里把「按词边界选一个词」改成「选中整块」（1.66.1）：

`dart
// PNote 1.66.1：手机长按先选中整块，继续拖动时由
// _onLongPressUpdateAndroid 跨块扩选。
final text = node.delta?.toPlainText() ?? '';
selection = text.isEmpty
    ? null
    : Selection.single(
        path: node.path,
        startOffset: 0,
        endOffset: text.length,
      );
`

原因：手机上按词选中的最小单位太小，选一段要拖很久；整块起步更接近
「先框住这一段，再往后带」。这两处不改上游其它逻辑，升级时照抄即可。
## keyboard_height_plugin 0.1.5 改了什么

对照 pub 缓存里的 0.1.5，**3 个文件**被改（`example/` 与 `test/` 没拷进来，共 12 个文件）。

### `pubspec.yaml`

```yaml
environment:
  # 1.64：原包写的是 <3.0.0，本项目 Dart 3.14 无法解析；源码只用到基础 API，放宽约束即可。
  sdk: ^3.14.0
  flutter: ">=3.22.0"
```

（原文是 `sdk: '>=2.19.6 <3.0.0'`、`flutter: ">=2.5.0"`。）

### `android/build.gradle`

- 删掉包内自带的 `buildscript {}` / `allprojects {}` 块（仓库根已经统一配好，留着会重复引入旧 AGP）。
- `compileSdkVersion 31` → `compileSdk 36`；`minSdkVersion 16` → `minSdk 24`。
- Java/Kotlin 从 1.8 提到 11（`sourceCompatibility`/`targetCompatibility`/`jvmTarget`）。
- 把 `namespace` 提到 `android {}` 里（AGP 8 要求）。

### `android/src/main/AndroidManifest.xml`

删掉 `package="com.nschairer.keyboard_height_plugin"`（AGP 8 改用 `build.gradle` 的 `namespace`）。

## 升级上游时怎么做

1. 用新版本覆盖目录内容（保留 `third_party/` 下的目录名）：
   - `third_party/appflowy_editor` ← `appflowy_editor-<新版本>` 的 `lib/`、`assets/`、
     `pubspec.yaml`、`CHANGELOG.md`、`LICENSE`、`README.md`
   - `third_party/keyboard_height_plugin` ← `keyboard_height_plugin-<新版本>` 的
     `lib/`、`android/`、`ios/`、`pubspec.yaml`、`LICENSE`、`README.md`
2. 按上面两节把补丁重新打上（如果上游已经自己导出了 `TableActions`，就删掉我们的 export）。
3. 更新本文件里的版本号与补丁清单，并在 `docs/CHANGELOG.md` 记一行。
4. 回归：
   ```bat
   flutter analyze
   flutter test
   flutter build windows --release
   flutter build apk --release --target-platform android-arm64
   ```
   重点看：表格下方操作栏（`pnote_table_bar.dart`）、代码块、图片、手机键盘高度（不遮挡输入框）。

## 快速核对「fork 是否只差这些」的小脚本

在项目根跑下面这段（需要 Python 3）：

```python
import hashlib, pathlib, sys

pairs = [
    ("third_party/appflowy_editor",
     pathlib.Path.home() / ".pub-cache/hosted/pub.dev/appflowy_editor-6.2.0"),
    ("third_party/keyboard_height_plugin",
     pathlib.Path.home() / ".pub-cache/hosted/pub.dev/keyboard_height_plugin-0.1.5"),
]

for local, upstream in pairs:
    print(f"== {local}")
    for path in sorted(pathlib.Path(local).rglob("*")):
        if not path.is_file():
            continue
        rel = path.relative_to(local)
        other = upstream / rel
        if not other.is_file():
            print(f"  只在 fork: {rel}")
            continue
        a = hashlib.sha256(path.read_bytes()).hexdigest()
        b = hashlib.sha256(other.read_bytes()).hexdigest()
        if a != b:
            print(f"  已修改: {rel}")
```

Windows 上 pub 缓存路径不同，把 `pathlib.Path.home() / ".pub-cache/..."` 换成
`%LOCALAPPDATA%\\Pub\\Cache\\hosted\\pub.flutter-io.cn\\...` 即可。
