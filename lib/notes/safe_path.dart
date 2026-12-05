/// 库内相对路径的净化与沙盒校验。
///
/// 同步报文里的路径来自对端，导入的路径来自外部文件，这两处都不能直接
/// `p.join(root, rel)` —— 一个 `../` 就能写到库外（评价报告里的路径穿越）。
/// 这里把「哪些相对路径算库内路径」收成一份规则，读、写、删共用。
///
/// 纯 Dart，不 import Flutter。
library;

import 'dart:io';

import 'package:path/path.dart' as p;

/// 不安全的库内路径（拒绝执行，调用方决定是跳过还是报错）。
class NotesUnsafePathException implements Exception {
  const NotesUnsafePathException(this.relPath);

  final String relPath;

  @override
  String toString() => '不安全的库内路径：$relPath';
}

/// 把外部给来的相对路径净化为库内路径（统一 `/` 分隔）。
///
/// 规则：
///   - 反斜杠一律当分隔符；不接受绝对路径、盘符、UNC；
///   - 不接受空段、`.`、`..`；
///   - 不接受 `.trash/`（回收站只由本机管理）与同步自己的元信息文件；
///   - 结果按 `/` 拼接，末尾不带分隔符。
///
/// 不安全时返回 null；调用方用 [absPathIn] 拿绝对路径。
String? safeRelPath(String raw) {
  if (raw.isEmpty) return null;
  if (raw.contains('\u0000')) return null;
  var rel = raw.replaceAll('\\', '/');
  if (rel.startsWith('/')) return null; // 绝对路径或 UNC
  if (rel.length >= 2 && rel[1] == ':') return null; // C:/...
  while (rel.startsWith('./')) {
    rel = rel.substring(2);
  }
  if (rel.isEmpty) return null;

  final parts = rel.split('/');
  for (final part in parts) {
    if (part.isEmpty || part == '.' || part == '..') return null;
  }
  final first = parts.first;
  if (first == '.trash') return null;
  final name = parts.last;
  if (name == '.sync.json' || name == '.purge.json' || name.endsWith('.tmp')) {
    return null;
  }
  return parts.join('/');
}

/// 库内相对路径 → 绝对路径；不在 [root] 内（或被净化拒绝）时抛异常。
String absPathIn(Directory root, String rel) {
  final clean = safeRelPath(rel);
  if (clean == null) throw NotesUnsafePathException(rel);
  final rootAbs = p.normalize(root.absolute.path);
  final target = p.normalize(p.join(rootAbs, clean));
  if (!p.isWithin(rootAbs, target)) {
    throw NotesUnsafePathException(rel);
  }
  return target;
}

/// 去掉 `.md` 的库内路径，用来推素材目录 `<id>.assets`。
String idPathOf(String rel) =>
    rel.toLowerCase().endsWith('.md') ? rel.substring(0, rel.length - 3) : rel;
