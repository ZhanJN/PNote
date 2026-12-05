import 'package:appflowy_editor/appflowy_editor.dart';

import 'pe_code_block.dart';

/// 1.64 PEditor 地基：Markdown 与 appflowy_editor 文档之间的转换。
///
/// 转换器主体由 appflowy_editor 提供；这里补五样上游缺的东西：
/// 1. fenced code block 解码成代码块节点（上游 `pre` 节点会被丢掉，见
///    [PeCodeBlockParser]）；
/// 2. 有序列表编号（上游每项都导出 `1.`，这里按连续列表重新编号）；
/// 3. 图片：旧内核写法 `![[素材名]]` 与编辑器图片节点互转（1.65）；
/// 4. 笔记引用：`[[名字]]` 与带 `href` 的文字互转（1.65）；
/// 5. 空行保真：读写时把「块与块之间的空行」记成空段落节点（1.66）。
///
/// 图片不做数据迁移，磁盘上永远是 `![[素材名]]`。进编辑器时临时编码成
/// `![](pnote:素材名)` 让上游解析成图片节点，再把节点地址换成素材的绝对路径
/// 交给 `Image.file` 渲染；导出时把绝对路径换回 `![[素材名]]`。
Document peDocumentFromMarkdown(
  String source, {
  String? Function(String name)? resolveImage,
}) {
  if (source.trim().isEmpty) {
    return Document.blank(withInitialText: true);
  }
  final prepared = _protectIndentedParagraphs(
    _separateImageBlocks(
      _normalizeLocalImagePaths(_encodeImageRefs(source)),
      _encodedImageLine,
    ),
  );
  Document document;
  try {
    document = markdownToDocument(
      prepared,
      markdownParsers: const [PeCodeBlockParser()],
    );
    document = _withBlankLines(document, prepared);
  } catch (_) {
    document = Document(
      root: Node(
        type: 'page',
        children: [paragraphNode(text: source)],
      ),
    );
  }
  if (resolveImage != null) {
    _applyImagePaths(document, resolveImage);
  }
  _applyNoteRefs(document);
  return document;
}

String peMarkdownFromDocument(Document document) {
  String text;
  try {
    text = documentToMarkdown(document).trimRight();
  } catch (_) {
    text = document.root.children
        .map((node) => node.delta?.toPlainText() ?? '')
        .join('\n')
        .trimRight();
  }
  // 1.66.1：不再在导出时「补空行」。空行只由源文件里真实存在的空行决定
  // （解析时由 [_withBlankLines] 记成空段落、导出时空段落正好还原一行）。
  // 以前这里会在每两个散行之间强插一行空行，下次打开又被物化成空段落，
  // 于是「按一次回车」保存后就多出一个空行（用户 2026-12-02 的反馈）。
  return renumberOrderedLists(
    _separateImageBlocks(
      _restoreIndentedParagraphs(_decodeImageRefs(_decodeNoteRefs(text))),
      _wikiImageLine,
    ),
  );
}

/// 把单个块导出成 Markdown 行，用来在源文件里定位它（空行保真用）。
/// 注意用 [Node.copyWith] 复制一份再编码：Node 的构造函数会把传进去的节点
/// 从原来的父子链表里摘下来，直接编码会掏空原文档。
List<String> _markdownLinesOf(Node node) {
  try {
    final single = Document(
      root: Node(type: 'page', children: [node.copyWith()]),
    );
    final lines = documentToMarkdown(single).split('\n');
    while (lines.isNotEmpty && lines.last.trim().isEmpty) {
      lines.removeLast();
    }
    return lines;
  } catch (_) {
    return [(node.delta?.toPlainText() ?? '').split('\n').first];
  }
}

/// 两个「块首行」是否同一行。上游导出的列表符号是 `*`，用户文件里常写 `-`，
/// 所以先剥掉结构前缀再比；表格行则忽略空格。
bool _sameBlockStart(String sourceLine, String encodedLine) {
  var a = sourceLine.trimRight();
  var b = encodedLine.trimRight();
  if (a.startsWith('|') && b.startsWith('|')) {
    return a.replaceAll(' ', '') == b.replaceAll(' ', '');
  }
  final prefix = RegExp(r'^(?:[-*+][ \t]+|\d+[.)][ \t]+|>[ \t]?|#{1,6}[ \t]+)');
  a = a.replaceFirst(prefix, '');
  b = b.replaceFirst(prefix, '');
  return a.trim() == b.trim();
}

/// 1.66：空行保真。上游解析时会把连续空行当分隔符吃掉。用户手动排版的空行
/// （例如段落之间隔两行）在打开再保存后就丢了。
///
/// 做法：解析出的每个顶层块，都能在源文本里按顺序找到它的第一行。把两块之间
/// 的空行数记下来，转成同样多的**空段落节点**——空段落导出时正好是一行空行。
/// 块顺序与源文本一致，找不到就跳过（保持上游默认）。
Document _withBlankLines(Document document, String source) {
  final children = document.root.children.toList();
  if (children.length < 2) {
    return document;
  }
  final lines = source.split('\n');
  final rebuilt = <Node>[];
  var cursor = 0;
  for (final child in children) {
    final block = _markdownLinesOf(child);
    if (block.isEmpty) {
      rebuilt.add(child);
      continue;
    }
    final first = block.first.trimRight();
    var i = cursor;
    var blanks = 0;
    while (i < lines.length && lines[i].trim().isEmpty) {
      blanks++;
      i++;
    }
    if (i < lines.length && _sameBlockStart(lines[i], first)) {
      for (var b = 0; b < blanks && b < 20; b++) {
        rebuilt.add(paragraphNode());
      }
      cursor = i + block.length;
    }
    rebuilt.add(child);
  }
  if (rebuilt.length == children.length) {
    return document;
  }
  return Document(
    root: Node(
      type: document.root.type,
      attributes: document.root.attributes,
      children: rebuilt,
    ),
  );
}

/// 中文笔记里很常见「首行缩进四个空格」——按 CommonMark 那是**缩进代码块**，
/// 上游会把整段解析成 code 节点：块里不能输入、回车没反应、导出还会变成
/// ``` 围栏（等于改坏用户的文件）。这里在解析前把行首的 4+ 空格 / 制表符
/// 换成 U+00A0（不换行空格，宽度和样子都一样），导出时再换回空格。
final RegExp _leadingIndent = RegExp(r'^(?: {4,}|\t+)');

String _protectIndentedParagraphs(String markdown) {
  return _mapOutsideCodeFences(markdown, (line) {
    final match = _leadingIndent.firstMatch(line);
    if (match == null) {
      return line;
    }
    final indent = match.group(0)!;
    final protected = StringBuffer();
    for (final unit in indent.split('')) {
      protected.write(unit == '\t' ? '    ' : ' ');
    }
    return protected.toString().replaceAll(' ', '\u00A0') +
        line.substring(indent.length);
  });
}

final RegExp _restoreIndent = RegExp(r'^\u00A0+');

String _restoreIndentedParagraphs(String markdown) {
  return markdown
      .split('\n')
      .map((line) {
        final match = _restoreIndent.firstMatch(line);
        if (match == null) {
          return line;
        }
        return match.group(0)!.replaceAll('\u00A0', ' ') +
            line.substring(match.end);
      })
      .join('\n');
}

final RegExp _orderedItem = RegExp(r'^(\s*)1\.\s');

/// 上游导出有序列表时每项都写 `1.`；按缩进层级重新编号为 1、2、3…
String renumberOrderedLists(String markdown) {
  final counters = <int, int>{};
  final out = <String>[];
  for (final line in markdown.split('\n')) {
    final match = _orderedItem.firstMatch(line);
    if (match != null) {
      final indent = match.group(1)!.length;
      counters.removeWhere((depth, _) => depth > indent);
      final number = (counters[indent] ?? 0) + 1;
      counters[indent] = number;
      out.add(
        line.replaceRange(
          match.start,
          match.end,
          '${match.group(1)}$number. ',
        ),
      );
      continue;
    }
    if (line.trim().isEmpty) {
      out.add(line);
      continue;
    }
    counters.clear();
    out.add(line);
  }
  return out.join('\n');
}

/// 编辑器内存里用的临时地址前缀，不会写进 Markdown 文件。
const String kPnoteImageScheme = 'pnote:';

final RegExp _imageMarkdownPattern =
    RegExp(r'!\[[^\]\n]*\]\(((?:[^()\n]|\([^()\n]*\))*)\)');
final RegExp _inlineImageRefPattern = RegExp(r'!\[\[([^\[\]\n]*)\]\]');
final RegExp _absolutePathPattern = RegExp(r'^(?:[A-Za-z]:[\\/]|/)');
final RegExp _schemePattern = RegExp(r'^[A-Za-z][A-Za-z0-9+.\-]*:');

/// 逐行改写，但跳过代码围栏里的内容（围栏里的 `![[…]]`、链接都是代码本身，
/// 不能被当成图片/笔记引用改写）。
String _mapOutsideCodeFences(
  String markdown,
  String Function(String line) transform,
) {
  final out = <String>[];
  var inFence = false;
  for (final line in markdown.split('\n')) {
    if (isCodeFenceLine(line)) {
      inFence = !inFence;
      out.add(line);
      continue;
    }
    out.add(inFence ? line : transform(line));
  }
  return out.join('\n');
}

/// 把 `![[素材名]]` 临时改写成上游能解析的 `![](pnote:素材名)`。
///
/// 1.65.3：原来只认「独立成行」的写法，真实笔记里常见
/// `![[照片.png]]接着写正文`（图片和正文粘在同一行，1.64 的编辑器写出来就
/// 是这样）。这种行上游解析不成图片，还会被后面的 `[[…]]` 笔记引用规则
/// 吃掉一半。现在统一拆成「图片单独一行 + 其余文字各自成行」。
String _encodeImageRefs(String markdown) {
  return _mapOutsideCodeFences(markdown, (line) {
    if (!line.contains('![[')) return line;
    final out = <String>[];
    var last = 0;
    for (final match in _inlineImageRefPattern.allMatches(line)) {
      final before = line.substring(last, match.start).trim();
      final name = match.group(1)!.trim();
      if (before.isNotEmpty) out.add(before);
      if (name.isNotEmpty) {
        out.add('![]($kPnoteImageScheme${_encodeImageName(name)})');
      } else {
        out.add(match.group(0)!);
      }
      last = match.end;
    }
    final rest = line.substring(last).trim();
    if (rest.isNotEmpty) out.add(rest);
    // 图片必须自成一个「块」（空行隔开），否则上游会把整段当成一个 paragraph，
    // 行内图片节点被丢掉（正文里只剩换行）。
    return out.join('\n\n');
  });
}

/// 独占一行的图片地址：解析前是 `![](pnote:…)`，导出后是 `![[素材名]]`。
final RegExp _encodedImageLine = RegExp(r'^!\[\]\(pnote:[^()\n]*\)$');
final RegExp _wikiImageLine = RegExp(r'^!\[\[[^\[\]\n]+\]\]$');

/// 把笔记里已经写死的本机图片地址（`![](C:\…\x (2).png)`）读回来时改写成
/// `![](pnote:素材名)`。
///
/// 1.66.3 之前，文件名带括号（重名时系统会加 ` (2)`）的图片在导出时匹配不到，
/// 绝对路径会直接写进 `.md`，退出编辑后图片就变成一行路径文本。解析前先
/// 救回来，下次保存即恢复成 `![[素材名]]`。
String _normalizeLocalImagePaths(String markdown) {
  return _mapOutsideCodeFences(markdown, (line) {
    if (!line.contains('](')) return line;
    return line.replaceAllMapped(_imageMarkdownPattern, (match) {
      final url = match.group(1)!.trim();
      if (url.startsWith(kPnoteImageScheme)) return match.group(0)!;
      if (!_absolutePathPattern.hasMatch(url)) return match.group(0)!;
      final name = _assetNameOf(url);
      if (name == null || name.isEmpty) return match.group(0)!;
      return '![]($kPnoteImageScheme${_encodeImageName(name)})';
    });
  });
}

/// 把「独占一行的图片」前后补成独立块。
///
/// 上游的 ImageNode 导出时不带换行：`![](…)\n第三段` 会粘成一行，下次解析
/// 又被并进 paragraph、图片节点直接丢掉（1.66.x 里「反复保存后图片消失」）。
/// 所以在解析前、导出后各补一次空行，跳过代码围栏。
String _separateImageBlocks(String markdown, RegExp imageLine) {
  final lines = markdown.split('\n');
  final out = <String>[];
  var inFence = false;
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (isCodeFenceLine(line)) {
      inFence = !inFence;
      out.add(line);
      continue;
    }
    final isImage = !inFence && imageLine.hasMatch(line.trim());
    if (isImage && out.isNotEmpty && out.last.trim().isNotEmpty) {
      out.add('');
    }
    out.add(line);
    if (isImage && i + 1 < lines.length && lines[i + 1].trim().isNotEmpty) {
      out.add('');
    }
  }
  return out.join('\n');
}

/// 把图片节点的临时地址换成素材的绝对路径，供 `Image.file` 渲染。
///
/// 地址可能是三种：`pnote:素材名`（我们改写出来的）、绝对路径（刚插进来的
/// 图）、裸素材名（1.64 的编辑器写出来的 `![图片](照片.png)`）——三种都要
/// 能解析成磁盘上的绝对路径，否则 `Image.file` 会拿相对路径去找，图片就
/// 永远显示不出来。
void _applyImagePaths(
  Document document,
  String? Function(String name) resolveImage,
) {
  void visit(Node node) {
    if (node.type == ImageBlockKeys.type) {
      final raw = node.attributes[ImageBlockKeys.url];
      if (raw is String && raw.isNotEmpty) {
        final name = _assetNameOf(raw);
        if (name != null && name.isNotEmpty) {
          final path = resolveImage(name);
          node.updateAttributes({
            ImageBlockKeys.url: (path == null || path.isEmpty) ? name : path,
          });
        }
      }
    }
    for (final child in node.children) {
      visit(child);
    }
  }

  visit(document.root);
}

/// 把上游导出的 `![](绝对路径)` 换回 `![[素材名]]`；网络图片保持原样。
///
/// 上游写图片时不会补换行，图片后面紧跟的正文会粘在同一行
/// （`![](路径)正文`）。这里顺手断开，免得下次打开又被 [_encodeImageRefs]
/// 拆一次、来回改文件。
String _decodeImageRefs(String markdown) {
  return _mapOutsideCodeFences(markdown, (line) {
    if (!line.contains('](')) return line;
    final out = StringBuffer();
    var last = 0;
    for (final match in _imageMarkdownPattern.allMatches(line)) {
      final name = _assetNameOf(match.group(1)!.trim());
      if (name == null || name.isEmpty) continue;
      out.write(line.substring(last, match.start));
      out.write('![[$name]]');
      last = match.end;
      if (last < line.length &&
          !line.substring(last).startsWith(RegExp(r'[ \t\r]'))) {
        out.write('\n');
      }
    }
    out.write(line.substring(last));
    return out.toString();
  });
}

String? _assetNameOf(String url) {
  if (url.startsWith(kPnoteImageScheme)) {
    return _decodeName(url.substring(kPnoteImageScheme.length));
  }
  if (_absolutePathPattern.hasMatch(url)) {
    return url.split(RegExp(r'[\\/]')).last;
  }
  if (url.contains('/') || url.contains('\\') || _schemePattern.hasMatch(url)) {
    return null;
  }
  return _decodeName(url);
}

String _decodeName(String encoded) {
  try {
    return Uri.decodeComponent(encoded);
  } catch (_) {
    return encoded;
  }
}

/// 图片名 → `pnote:` 地址里的名字。
///
/// `Uri.encodeComponent` 不转义圆括号，但文件名里的 `(` `)`（重名时系统会加
/// ` (2)`）会把 Markdown 的 `![](…)` 括号提前闭合，上游解析直接丢图。这里
/// 手动把它们也转义掉（1.66.3）。
String _encodeImageName(String name) => Uri.encodeComponent(name)
    .replaceAll('(', '%28')
    .replaceAll(')', '%29');

/// 旧内核的笔记引用写法：`[[笔记名]]`，可以带 `#锚点`。
///
/// 和图片一样不做数据迁移：磁盘上保持 `[[名字]]` 原样。进编辑器时把这段
/// 文字换成「带 `href` 属性的文字」（appflowy 的链接就是这样存的），这样
/// 点得动；导出时再把链接换回 `[[名字]]`。
const String kPnoteNoteScheme = 'pnote:note:';

final RegExp _noteRefPattern = RegExp(r'\[\[([^\[\]\n]+)\]\]');
final RegExp _noteLinkMarkdownPattern = RegExp(
  r'\[([^\[\]\n]+)\]\(pnote:note:[^)\n]*\)',
);

/// `[[名字]]` → 编辑器里用的链接地址；不是 `[[…]]` 写法时原样拼进去。
String peNoteRefHref(String raw) {
  return '$kPnoteNoteScheme${Uri.encodeComponent(peNoteRefBody(raw))}';
}

/// `[[名字]]` → `名字`（编辑器里显示不带方括号的链接）；别的原样返回。
String peNoteRefBody(String raw) {
  final trimmed = raw.trim();
  if (trimmed.startsWith('[[') &&
      trimmed.endsWith(']]') &&
      trimmed.length > 4) {
    return trimmed.substring(2, trimmed.length - 2);
  }
  return trimmed;
}

/// 链接地址 → `[[名字]]`；不是笔记引用时返回 null。
String? peNoteRefRaw(String href) {
  if (!href.startsWith(kPnoteNoteScheme)) {
    return null;
  }
  final body = _decodeName(href.substring(kPnoteNoteScheme.length));
  if (body.isEmpty) {
    return null;
  }
  return '[[$body]]';
}

/// 把段落里行内的 `[[名字]]` 换成带 `href` 的文字（编辑器里才点得动）。
///
/// 只动文本类块；代码块里的 `[[…]]` 保持原样。
void _applyNoteRefs(Document document) {
  void visit(Node node) {
    final delta = node.delta;
    if (delta != null &&
        node.type != 'text' &&
        node.type != PnoteCodeBlockKeys.type) {
      final updated = _splitNoteRefs(delta);
      if (updated != null) {
        node.updateAttributes({ParagraphBlockKeys.delta: updated.toJson()});
      }
    }
    for (final child in node.children) {
      visit(child);
    }
  }

  visit(document.root);
}

Delta? _splitNoteRefs(Delta delta) {
  if (!delta.toPlainText().contains('[[')) {
    return null;
  }
  final next = Delta();
  var changed = false;
  for (final operation in delta) {
    if (operation is! TextInsert) {
      next.add(operation);
      continue;
    }
    final text = operation.text;
    final attributes = operation.attributes;
    var start = 0;
    for (final match in _noteRefPattern.allMatches(text)) {
      if (match.start > start) {
        next.insert(text.substring(start, match.start), attributes: attributes);
      }
      next.insert(
        match.group(1)!,
        attributes: {
          ...?attributes,
          AppFlowyRichTextKeys.href: peNoteRefHref(match.group(0)!),
        },
      );
      changed = true;
      start = match.end;
    }
    if (start < text.length) {
      next.insert(text.substring(start), attributes: attributes);
    }
  }
  return changed ? next : null;
}

/// 把 `[[名字]](pnote:note:…)` 换回 `[[名字]]`。普通链接不动，代码围栏里不动。
String _decodeNoteRefs(String markdown) {
  return _mapOutsideCodeFences(markdown, (line) {
    return line.replaceAllMapped(
      _noteLinkMarkdownPattern,
      (match) => '[[${match.group(1)}]]',
    );
  });
}
