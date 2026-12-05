import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pnote/notes/safe_path.dart';

/// 同步报文与导入路径的净化规则（1.66.3）。
void main() {
  test('safeRelPath：正常路径原样保留，统一成 / 分隔', () {
    expect(safeRelPath('2026/11/x.md'), '2026/11/x.md');
    expect(safeRelPath(r'2026\11\x.md'), '2026/11/x.md');
    expect(safeRelPath('./a/b.png'), 'a/b.png');
    expect(safeRelPath('.groups.json'), '.groups.json');
    expect(safeRelPath('导入/Obsidian/笔记.md'), '导入/Obsidian/笔记.md');
  });

  test('safeRelPath：拒绝跳出库根、绝对路径与同步元信息', () {
    expect(safeRelPath(''), isNull);
    expect(safeRelPath('../x.md'), isNull);
    expect(safeRelPath(r'..\x.md'), isNull);
    expect(safeRelPath('a/../../b.md'), isNull);
    expect(safeRelPath('/etc/passwd'), isNull);
    expect(safeRelPath(r'C:\Windows\x.md'), isNull);
    expect(safeRelPath('a//b.md'), isNull);
    expect(safeRelPath('.trash/bucket/x.md'), isNull);
    expect(safeRelPath('.sync.json'), isNull);
    expect(safeRelPath('.purge.json'), isNull);
    expect(safeRelPath('a/b.md.tmp'), isNull);
  });

  test('absPathIn：拼出库内绝对路径，越界时抛异常', () {
    final root = Directory.systemTemp.createTempSync('pnote_safe_');
    addTearDown(() => root.deleteSync(recursive: true));

    expect(absPathIn(root, 'a/b.md'), p.join(root.path, 'a', 'b.md'));
    expect(
      () => absPathIn(root, '../x.md'),
      throwsA(isA<NotesUnsafePathException>()),
    );
  });

  test('idPathOf：去掉 .md 得到素材目录前缀', () {
    expect(idPathOf('2026/11/x.md'), '2026/11/x');
    expect(idPathOf('2026/11/x.MD'), '2026/11/x');
    expect(idPathOf('2026/11/x.png'), '2026/11/x.png');
  });
}
