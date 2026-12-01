import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

import 'notes_paths.dart';

/// 1.66：把整个笔记库打成一个 zip（换机、备份、发给别人看）。
///
/// 内容就是笔记库目录本身：`年/月/*.md`、每篇的 `.assets` 素材、`.groups.json`
/// 分组、`.sync.json` 同步状态都原样打包，跳过 `.trash`（回收站里的东西）。
/// 目标默认放在笔记库的**上一级**（电脑上就是 `…\PNote_1.64\PNote导出-….zip`），
/// 用户自己能找到；也可以传 [targetPath] 指定别处。
Future<File> exportNotesZip({
  String? targetPath,
  void Function(double progress)? onProgress,
}) async {
  final root = await notesRoot();
  final dest = targetPath ?? _uniqueExportPath(root);
  final zip = ZipFileEncoder();
  await zip.zipDirectory(
    root,
    filename: dest,
    followLinks: false,
    filter: (entity, progress) {
      final rel = p.relative(entity.path, from: root.path);
      final parts = p.split(rel);
      if (parts.any((seg) => seg == '.trash')) {
        return ZipFileOperation.skip;
      }
      return ZipFileOperation.include;
    },
    onProgress: onProgress,
  );
  return File(dest);
}

/// 导出文件默认路径：`<笔记库上一级>/PNote导出-yyyyMMdd-HHmm.zip`，重名加 -2。
String _uniqueExportPath(Directory root) {
  final parent = p.dirname(root.path);
  final now = DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  final stamp =
      '${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}';
  var dest = p.join(parent, 'PNote导出-$stamp.zip');
  var n = 2;
  while (File(dest).existsSync()) {
    dest = p.join(parent, 'PNote导出-$stamp-$n.zip');
    n++;
  }
  return dest;
}
