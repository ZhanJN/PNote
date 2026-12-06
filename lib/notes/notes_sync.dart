/// 笔记同步的「文件那一侧」：扫库打版本、读字节、落远端改动。
///
/// 设计取舍（写进《PNote项目说明》8.12 与 ADR-044/045）：
///   - 版本是**按文件**记的，存在库根的 `.sync.json` 里；笔记本身仍然是
///     干净的 Markdown，不带任何同步标记 —— 拷走整库，别的编辑器照样能开。
///   - 版本用 HLC（和任务共用同一个时钟，存在 meta 表里），不用文件修改时间：
///     墙钟可以被用户改、两台机器会漂移，拿它判先后会出现「昨天的覆盖今天」。
///   - 判断「内容有没有变」用内容指纹（FNV-1a 64），不看时间：只要字节没变，
///     版本就不动，同步时也不会重复发送。
///   - 冲突按用户 2026-11-24 的选择处理：**后改的覆盖先改的**（版本大者胜）。
///     若两边都改过，输的那份不会留副本 —— 这是用户明确要的简单行为。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'package:pnote/sync/hlc.dart';
import 'package:pnote/sync/notes_channel.dart';
import 'package:pnote/notes/notes_paths.dart';
import 'package:pnote/notes/safe_path.dart';

/// 同步元信息文件名（库根下）。带点开头，扫库时会被跳过。
const String kSyncStateFileName = '.sync.json';

/// 单个文件的大小上限：超过就不同步（防止一个视频把整次同步拖死）。
// 1.56：附件单文件上限从 4 MB 提到 32 MB —— 手机拍的照片常常 5–15 MB，
// 以前会被静默跳过，用户看到的就是「图片没同步过去」。报文本身按 1 MB
// 分帧（kBlobChunkBytes），所以放大上限不会撑爆单帧。
const int kMaxSyncFileBytes = 32 * 1024 * 1024;

/// 扫到「一个文件都没有」时的护栏门槛（1.66.3）。
///
/// 同步记录里有这么多文件、这一轮却一个都没扫到，按删除传出去几乎肯定是
/// 库目录出了问题（被清空 / 换盘 / 外部工具正在搬），不是用户真的删了这么多。
const int kMinFilesForEmptyGuard = 10;

/// 同步被主动拒绝（不是网络问题），message 直接给用户看。
class NotesSyncException implements Exception {
  const NotesSyncException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 内容指纹：FNV-1a 64 位，转成 16 位十六进制。
///
/// 不用 sha256 是为了不引入 crypto 依赖；这里只需要「变了没有」，
/// 不需要抗碰撞强度的密码学保证。
String fnv1a64(List<int> bytes) {
  var hash = 0xcbf29ce484222325;
  for (final b in bytes) {
    hash ^= b & 0xff;
    hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
  }
  return hash.toRadixString(16).padLeft(16, '0');
}

class NotesSync {
  NotesSync({
    required this.clock,
    required this.persistClock,
    this.rootOf,
  });

  final HlcClock clock;

  /// 笔记库根的取法；默认用 notesRoot()。测试里注入两个临时库，
  /// 好让「两台设备」在同一个进程里互相同步。
  final Future<Directory> Function()? rootOf;

  /// 推进过时钟之后要写回数据库（能跟任务共用同一个 meta 键）。
  final Future<void> Function() persistClock;

  /// 对端改动落到本地磁盘之后发一次，供界面刷新列表。
  ///
  /// 不能用 `SyncService.applied`：那个事件在 `apply()` **之前**就发了，
  /// 界面按它刷新拿到的还是旧列表（2026-12-05「第一次同步手机没删」）。
  final StreamController<void> _changes = StreamController<void>.broadcast();

  Stream<void> get changes => _changes.stream;

  /// App 退出时释放。
  void dispose() {
    if (!_changes.isClosed) _changes.close();
  }

  Future<Directory> _root() async => rootOf?.call() ?? notesRoot();

  Future<File> _stateFile() async {
    final root = await _root();
    return File(p.join(root.path, kSyncStateFileName));
  }

  /// 读元信息；文件不存在、坏掉、类型不对都返回空状态（绝不让同步崩掉）。
  Future<NotesSyncState> readState() async {
    try {
      final file = await _stateFile();
      if (!await file.exists()) return const NotesSyncState();
      final raw = jsonDecode(await file.readAsString());
      if (raw is! Map) return const NotesSyncState();
      final map = Map<String, Object?>.from(raw);

      final files = <String, NoteVersion>{};
      final filesRaw = map['files'];
      if (filesRaw is Map) {
        for (final entry in filesRaw.entries) {
          final key = entry.key;
          final value = entry.value;
          if (key is! String || value is! Map) continue;
          try {
            files[key] = NoteVersion.fromJson(Map<String, Object?>.from(value));
          } on FormatException {
            continue;
          }
        }
      }

      final deleted = <String, Hlc>{};
      final deletedRaw = map['deleted'];
      if (deletedRaw is Map) {
        for (final entry in deletedRaw.entries) {
          final key = entry.key;
          final value = entry.value;
          if (key is! String || value is! Map) continue;
          try {
            deleted[key] = Hlc.fromJson(Map<String, Object?>.from(value));
          } on FormatException {
            continue;
          }
        }
      }

      final purged = <String, Hlc>{};
      final purgedRaw = map['purged'];
      if (purgedRaw is Map) {
        for (final entry in purgedRaw.entries) {
          final key = entry.key;
          final value = entry.value;
          if (key is! String || value is! Map) continue;
          try {
            purged[key] = Hlc.fromJson(Map<String, Object?>.from(value));
          } on FormatException {
            continue;
          }
        }
      }
      return NotesSyncState(files: files, deleted: deleted, purged: purged);
    } on Object {
      return const NotesSyncState();
    }
  }

  Future<void> _writeState(NotesSyncState state) async {
    final file = await _stateFile();
    final body = <String, Object?>{
      'files': {
        for (final entry in state.files.entries) entry.key: entry.value.toJson(),
      },
      'deleted': {
        for (final entry in state.deleted.entries) entry.key: entry.value.toJson(),
      },
      'purged': {
        for (final entry in state.purged.entries) entry.key: entry.value.toJson(),
      },
    };
    final text = const JsonEncoder.withIndent('  ').convert(body);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(text, flush: true);
    await tmp.rename(file.path);
  }

  /// 扫一遍库：内容变了的文件打一个新版本，删掉的文件留一条墓碑。
  ///
  /// 这是同步的「准备动作」：先让磁盘现状和元信息对齐，之后报文的比较才有意义。
  Future<NotesSyncState> scan() async {
    final root = await _root();
    final previous = await readState();
    final nextFiles = <String, NoteVersion>{};
    final present = <String>{};
    var ticked = false;

    for (final file in _walk(root)) {
      final rel = _relPath(root, file);
      present.add(rel);
      final bytes = await file.readAsBytes();
      final sha = fnv1a64(bytes);
      final old = previous.files[rel];
      if (old != null && old.sha == sha) {
        nextFiles[rel] = old;
        continue;
      }
      nextFiles[rel] = NoteVersion(
        hlc: clock.send(),
        sha: sha,
        size: bytes.length,
      );
      ticked = true;
    }

    // 护栏：同步记录里明明有一批文件，这一轮却一个都没扫到 —— 多半是库目录被
    // 清空、换了位置，或者外部工具正在搬文件。照常写墓碑会把对端这些笔记当成
    // 「已删除」，对端再把删除应用回来，两边就都进了回收站（2026-12-05 真实事故）。
    // 少于 kMinFilesForEmptyGuard 篇时仍按普通删除处理，避免误伤「删光最后一篇」。
    if (present.isEmpty &&
        previous.files.length >= kMinFilesForEmptyGuard) {
      throw NotesSyncException(
        '笔记库当前是空的（扫到 0 个文件），但同步记录里有 ${previous.files.length} 个文件。'
        '为避免把对端的笔记当成删除，本次同步已取消。请先确认笔记库目录没有被清空或换位置。',
      );
    }

    final nextDeleted = <String, Hlc>{...previous.deleted};
    for (final entry in previous.files.entries) {
      if (present.contains(entry.key)) continue;
      // 曾经同步过、现在磁盘上没了 → 是本地删除，留墓碑把删除传出去。
      //
      // 墓碑必须「晚于被删掉的那个版本」。对端时钟比本机快时（手机和电脑
      // 差几秒很常见），只按本机时钟打时间戳会出现：第一次同步对端版本更大、
      // 不删；等本机在交换里收到对端时钟后再点一次，墓碑才够新（2026-12-05
      // 用户实测「要点两次才删掉」）。先 receive 那个已知版本再 send，
      // 墓碑就因果上晚于它，一次就能删。
      clock.receive(entry.value.hlc);
      nextDeleted[entry.key] = clock.send();
      ticked = true;
    }
    for (final entry in nextFiles.entries) {
      nextDeleted.remove(entry.key);
    }

    // 「彻底删除」的暂存：给每个路径盖一个版本，写成 purged 记录。
    //
    // 暂存清单里的路径由 NotesStore 写：1.66.3 起是库内相对路径
    // （`2026/11/x.md`）；旧版本留下的是纯文件名，仍按「同名」处理。
    final nextPurged = <String, Hlc>{...previous.purged};
    final queued = await _takePurgeQueue(root);
    for (final raw in queued) {
      final key = safeRelPath(raw);
      if (key == null) continue; // 不认识的路径直接丢掉，别把危险值带进元信息
      // 同墓碑：彻底删除的版本也要晚于被删掉的版本，否则对端会当成「你旧了」。
      final known = _knownVersion(previous, nextFiles, key);
      if (known != null) clock.receive(known);
      nextPurged[key] = clock.send();
      if (key.contains('/')) {
        nextDeleted.remove(key);
        nextFiles.remove(key);
      } else {
        nextDeleted.removeWhere((rel, _) => _nameOf(rel) == key);
        nextFiles.removeWhere((rel, _) => _nameOf(rel) == key);
      }
      ticked = true;
    }
    // 同一路径的文件又出现（比如从备份里救回来）→ 撤销彻底的删除记录。
    // 旧格式（纯文件名）继续按同名判断，避免升级后旧记录永远拦着新文件。
    for (final rel in present) {
      nextPurged.removeWhere(
        (key, _) => key == rel || (!key.contains('/') && key == _nameOf(rel)),
      );
    }

    final state = NotesSyncState(
      files: nextFiles,
      deleted: nextDeleted,
      purged: nextPurged,
    );
    await _writeState(state);
    if (ticked) await persistClock();
    return state;
  }

  /// 这个路径最后一次已知的版本（给墓碑/彻底删除挑一个「更晚」的时间用）。
  ///
  /// 新记录按相对路径精确找；旧记录只有文件名，仍按同名兜底。
  Hlc? _knownVersion(
    NotesSyncState previous,
    Map<String, NoteVersion> nextFiles,
    String key,
  ) {
    final direct = nextFiles[key] ?? previous.files[key];
    if (direct != null) return direct.hlc;
    for (final entry in previous.files.entries) {
      if (_nameOf(entry.key) == key) return entry.value.hlc;
    }
    return previous.deleted[key];
  }

  /// 这个路径是不是「彻底删除之后又重新长出来的」。
  ///
  /// 同步状态可能滞后（服务端先 apply 再 scan），所以不能只看版本：
  /// 文件修改时间晚于墓碑，也说明它在删除之后被重新创建或导入过。
  Future<bool> _createdAfterPurge(
    Directory root,
    String key,
    Hlc stamp,
    Map<String, NoteVersion> files,
  ) async {
    final byName = !key.contains('/');
    final versions = byName
        ? files.entries.where((e) => _nameOf(e.key) == key).map((e) => e.value)
        : <NoteVersion>[if (files[key] != null) files[key]!];
    if (versions.any((v) => v.hlc > stamp)) return true;
    try {
      final targets = byName
          ? _walk(root).where((f) => p.basename(f.path) == key)
          : <File>[File(absPathIn(root, key))];
      for (final file in targets) {
        if (file.existsSync() &&
            file.statSync().modified.millisecondsSinceEpoch > stamp.ms) {
          return true;
        }
      }
    } catch (_) {
      // 路径不安全或读不到：当作没重建，按删除处理。
    }
    return false;
  }

  /// 读若干路径的字节，用于发给对端。
  ///
  /// 超过上限、路径不安全或读不到的文件直接跳过，并把原因计数带回去；
  /// 这里不抛异常，免得一个权限问题毁掉整趟同步。
  Future<NoteReadResult> readBlobs(List<String> paths) async {
    final root = await _root();
    final state = await readState();
    final out = <NoteBlob>[];
    var skippedLarge = 0;
    var skippedUnsafe = 0;
    var skippedMissing = 0;
    for (final rel in paths) {
      final version = state.files[rel];
      if (version == null) {
        skippedMissing++;
        continue;
      }
      if (version.size > kMaxSyncFileBytes) {
        skippedLarge++;
        continue;
      }
      final String abs;
      try {
        abs = absPathIn(root, rel);
      } on NotesUnsafePathException {
        skippedUnsafe++;
        continue;
      }
      final file = File(abs);
      if (!await file.exists()) {
        skippedMissing++;
        continue;
      }
      final bytes = await file.readAsBytes();
      if (bytes.length > kMaxSyncFileBytes) {
        skippedLarge++;
        continue;
      }
      out.add(NoteBlob(
        path: rel,
        hlc: version.hlc,
        sha: fnv1a64(bytes),
        bytes: bytes,
      ));
    }
    return NoteReadResult(
      blobs: out,
      skippedLarge: skippedLarge,
      skippedUnsafe: skippedUnsafe,
      skippedMissing: skippedMissing,
    );
  }

  /// 落对端的删除与内容。规则：版本大者胜；本机更新的不动。
  Future<NotesApplyReport> apply(
    NotesSyncState remote,
    List<NoteBlob> blobs,
  ) async {
    final root = await _root();
    final local = await readState();
    final maxRemote = remote.maxHlc;
    var received = false;
    if (maxRemote != null) {
      clock.receive(maxRemote);
      received = true;
    }

    final files = <String, NoteVersion>{...local.files};
    final deleted = <String, Hlc>{...local.deleted};
    final purged = <String, Hlc>{...local.purged};
    var deletedCount = 0;
    var purgedCount = 0;
    var written = 0;
    var skippedOld = 0;
    var skippedUnsafe = 0;

    // 0. 彻底删除：对端清空过回收站。新记录是库内相对路径，只抹这一篇；
    // 旧记录只有文件名，仍按「同名」抹（升级兼容），见 NotesSyncState.purged。
    // 先收集、最后整批擦除：每篇都扫一遍回收站的话，几千个桶会把同步拖到
    // 15s 的单帧超时之外（1.66.4）。
    final purgeKeys = <String>[];
    for (final entry in remote.purged.entries) {
      final key = safeRelPath(entry.key);
      if (key == null) {
        skippedUnsafe++;
        continue;
      }
      final stamp = entry.value;
      final mine = purged[key];
      if (mine != null && !(stamp > mine)) continue;
      // 彻底删除会被对端原样回传（对端应用后也会记进自己的 purged，下一轮
      // 随 state 回显）。如果这个路径在删除之后又被新建/导入过，本机文件
      // 更新，就不能再抹——否则「导入笔记 → 同步 → 被老删除记录抹掉」。
      if (await _createdAfterPurge(root, key, stamp, files)) {
        purged.remove(key);
        continue;
      }
      purgeKeys.add(key);
      if (key.contains('/')) {
        files.remove(key);
        deleted.remove(key);
      } else {
        files.removeWhere((rel, _) => _nameOf(rel) == key);
        deleted.removeWhere((rel, _) => _nameOf(rel) == key);
      }
      purged[key] = stamp;
    }
    if (purgeKeys.isNotEmpty) {
      purgedCount += await _erasePurgedBatch(root, purgeKeys);
    }

    // 1. 删除：远端墓碑比本机版本新才真的删，且只挪进 .trash，能人工找回。
    for (final entry in remote.deleted.entries) {
      final rel = safeRelPath(entry.key);
      final tomb = entry.value;
      if (rel == null) {
        skippedUnsafe++;
        continue;
      }
      if (_purgeHits(purged, rel)) continue; // 已经彻底删了，别再进回收站
      final mine = files[rel];
      if (mine != null && !(tomb > mine.hlc)) continue;
      final existingTomb = deleted[rel];
      if (existingTomb != null && existingTomb > tomb) continue;
      final String abs;
      try {
        abs = absPathIn(root, rel);
      } on NotesUnsafePathException {
        skippedUnsafe++;
        continue;
      }
      final file = File(abs);
      if (await file.exists()) {
        await _moveToTrash(root, rel, file);
        deletedCount++;
      }
      files.remove(rel);
      deleted[rel] = tomb;
    }

    // 2. 内容：远端版本更大就覆盖本地。
    for (final blob in blobs) {
      final rel = safeRelPath(blob.path);
      if (rel == null) {
        skippedUnsafe++;
        continue;
      }
      // 墓碑比内容新才拦：彻底删除之后又重新导入/新建的同路径笔记，内容
      // 版本更大，应该救回来（1.66.5）。
      final purgeStamp = purged[rel] ?? purged[_nameOf(rel)];
      if (purgeStamp != null && !(blob.hlc > purgeStamp)) continue;
      final mine = files[rel];
      if (mine != null && mine.hlc > blob.hlc) {
        skippedOld++;
        continue;
      }
      if (mine != null && mine.hlc == blob.hlc && mine.sha == blob.sha) {
        deleted.remove(rel);
        continue;
      }
      final String targetPath;
      try {
        targetPath = absPathIn(root, rel);
      } on NotesUnsafePathException {
        skippedUnsafe++;
        continue;
      }
      final target = File(targetPath);
      await target.parent.create(recursive: true);
      final tmp = File('$targetPath.tmp');
      await tmp.writeAsBytes(blob.bytes, flush: true);
      await tmp.rename(target.path);
      files[rel] = NoteVersion(
        hlc: blob.hlc,
        sha: fnv1a64(blob.bytes),
        size: blob.bytes.length,
      );
      deleted.remove(rel);
      // 内容比墓碑新：撤销这条彻底删除，否则下一轮同步又会被它拦住。
      purged.remove(rel);
      purged.remove(_nameOf(rel));
      written++;
    }

    await _writeState(
      NotesSyncState(files: files, deleted: deleted, purged: purged),
    );
    if (received || written > 0 || deletedCount > 0 || purgedCount > 0) {
      await persistClock();
    }
    if (received || written > 0 || deletedCount > 0 || purgedCount > 0) {
      // 落盘之后再通知，界面重读到的才是新状态。
      if (!_changes.isClosed) _changes.add(null);
    }
    return NotesApplyReport(
      written: written,
      deleted: deletedCount,
      purged: purgedCount,
      skippedOld: skippedOld,
      skippedUnsafe: skippedUnsafe,
    );
  }

  /// 给传输层用的四个动作。
  NotesChannel toChannel() => NotesChannel(
        describe: scan,
        read: readBlobs,
        apply: apply,
        persistClock: persistClock,
        changes: _changes.stream,
      );

  // --- 文件系统小工具 ---------------------------------------------------

  Iterable<File> _walk(Directory root) sync* {
    if (!root.existsSync()) return;
    for (final entity in root.listSync(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final rel = _relPath(root, entity);
      if (_isIgnored(rel)) continue;
      yield entity;
    }
  }

  bool _isIgnored(String rel) {
    if (rel.startsWith('.trash/')) return true;
    final name = p.posix.basename(rel);
    if (name == kSyncStateFileName || name == '.order.json') return true;
    if (name == kPurgeQueueFileName) return true; // 彻底删除的暂存清单
    // 1.54：组清单（含每篇归属、折叠、手动顺序）随笔记同步，整文件按
    // HLC 后写者胜——组数据很小，不为此再拆字段级合并。
    if (name.endsWith('.tmp')) return true; // 原子写的中间文件
    return false;
  }

  String _relPath(Directory root, File file) =>
      p.relative(file.path, from: root.path).replaceAll('\\', '/');

  /// 路径 → 文件名（同步路径一律 `/` 分隔）。
  String _nameOf(String path) {
    final slash = path.lastIndexOf('/');
    return slash < 0 ? path : path.substring(slash + 1);
  }

  /// 取走「刚在回收站里彻底删掉」的暂存清单，并把文件删掉。
  ///
  /// 读完就删：即使这一趟同步没成功，这些名字也已经变成 `purged` 记录
  /// 留在 `.sync.json` 里了，不会丢。
  Future<List<String>> _takePurgeQueue(Directory root) async {
    final file = File(p.join(root.path, kPurgeQueueFileName));
    if (!await file.exists()) return const [];
    try {
      final raw = jsonDecode(await file.readAsString());
      if (raw is! List) return const [];
      final out = <String>[
        for (final item in raw)
          if (item is String && item.isNotEmpty) item,
      ];
      await file.delete();
      return out;
    } on Object {
      return const [];
    }
  }

  /// 按文件名把一篇笔记彻底抹掉：正文、素材目录、以及回收站里的同名副本。
  ///
  /// 返回「真正删掉了几份正文」——素材与回收站副本不计入，界面上那个数字
  /// 表达的是「几篇笔记」。
  Future<int> _eraseByName(Directory root, String name) async {
    var articles = 0;
    final stem = name.toLowerCase().endsWith('.md')
        ? name.substring(0, name.length - 3)
        : name;

    for (final abs in _pathsMatching(root, name)) {
      final file = File(abs);
      try {
        if (await file.exists()) {
          await file.delete();
          if (name.toLowerCase().endsWith('.md')) articles++;
        }
      } on FileSystemException {
        // 删不掉就跳过：不因为一个文件卡住整趟同步。
      }
    }
    // 素材目录可能还留在「年/月」下（正文已经被删或被挪走了），单独收一遍。
    await _eraseAssetDirs(root, '$stem.assets');
    return articles;
  }

  /// 删掉库里所有名为 [dirName] 的目录（素材目录，可能同时存在回收站副本）。
  Future<void> _eraseAssetDirs(Directory root, String dirName) async {
    if (!root.existsSync()) return;
    for (final entity in root.listSync(recursive: true, followLinks: false)) {
      if (entity is! Directory) continue;
      if (p.basename(entity.path) != dirName) continue;
      try {
        await entity.delete(recursive: true);
      } on FileSystemException {
        // 忽略
      }
    }
  }

  /// 库内（含 `.trash/`）所有文件名等于 [name] 的文件的绝对路径。
  List<String> _pathsMatching(Directory root, String name) {
    final out = <String>[];
    if (!root.existsSync()) return out;
    for (final entity in root.listSync(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      if (p.basename(entity.path) != name) continue;
      out.add(entity.path);
    }
    return out;
  }

  /// 这个路径是否被彻底删除记录覆盖：精确路径，或旧格式的纯文件名。
  bool _purgeHits(Map<String, Hlc> purged, String rel) =>
      purged.containsKey(rel) || purged.containsKey(_nameOf(rel));

  /// 批量彻底删除：回收站只扫一遍，避免「每删一篇就整棵扫一次」。
  ///
  /// 对端清空回收站时会一次推来成百上千条 purged；逐条扫描 `.trash`
  /// 在手机上会超过 15 秒的单帧超时，对端于是报「对方没有及时回复」。
  Future<int> _erasePurgedBatch(Directory root, List<String> keys) async {
    final rels = <String>[];
    final names = <String>[];
    for (final key in keys) {
      if (key.contains('/')) {
        rels.add(key);
      } else {
        names.add(key);
      }
    }
    final snapshot = rels.isEmpty ? null : _trashSnapshot(root);
    var articles = 0;
    for (final rel in rels) {
      articles += await _eraseByRel(root, rel, trashFiles: snapshot, prune: false);
    }
    for (final name in names) {
      articles += await _eraseByName(root, name);
    }
    await _pruneTrashDirs(root);
    return articles;
  }

  /// 回收站快照：桶内相对路径 → 实体。批量擦除时只扫一遍回收站。
  Map<String, FileSystemEntity> _trashSnapshot(Directory root) {
    final out = <String, FileSystemEntity>{};
    final trash = Directory(p.join(root.path, '.trash'));
    if (!trash.existsSync()) return out;
    for (final bucket in trash.listSync(followLinks: false)) {
      if (bucket is! Directory) continue;
      for (final entity in bucket.listSync(recursive: true, followLinks: false)) {
        final rel =
            p.relative(entity.path, from: bucket.path).replaceAll(p.separator, '/');
        out[rel] = entity;
      }
    }
    return out;
  }

  /// 精确抹掉库内 [rel] 这一篇：正文、素材目录，以及回收站桶里的同路径副本。
  ///
  /// [trashFiles] 是回收站快照；传 null 时退回逐桶查找（单条路径用）。
  Future<int> _eraseByRel(
    Directory root,
    String rel, {
    Map<String, FileSystemEntity>? trashFiles,
    bool prune = true,
  }) async {
    final clean = safeRelPath(rel);
    if (clean == null) return 0;
    var articles = 0;
    final id = idPathOf(clean);
    final targets = <String>[clean, '$id.assets'];
    for (final target in targets) {
      try {
        final abs = absPathIn(root, target);
        final type = FileSystemEntity.typeSync(abs);
        if (type == FileSystemEntityType.file) {
          File(abs).deleteSync();
          if (target.toLowerCase().endsWith('.md')) articles++;
        } else if (type == FileSystemEntityType.directory) {
          Directory(abs).deleteSync(recursive: true);
        }
      } on Object {
        // 删不掉就跳过：不因为一个文件卡住整趟同步。
      }
    }
    if (trashFiles != null) {
      for (final target in targets) {
        final entity = trashFiles[target];
        if (entity == null) continue;
        try {
          if (entity is File) {
            entity.deleteSync();
            if (target.toLowerCase().endsWith('.md')) articles++;
          } else if (entity is Directory) {
            entity.deleteSync(recursive: true);
          }
        } on Object {
          // 可能已被同一批里的另一条删掉，或删不动：跳过。
        }
      }
    } else {
      final trash = Directory(p.join(root.path, '.trash'));
      if (trash.existsSync()) {
        for (final bucket in trash.listSync(followLinks: false)) {
          if (bucket is! Directory) continue;
          for (final target in targets) {
            final path = p.join(bucket.path, target.replaceAll('/', p.separator));
            try {
              final type = FileSystemEntity.typeSync(path);
              if (type == FileSystemEntityType.file) {
                File(path).deleteSync();
                if (target.toLowerCase().endsWith('.md')) articles++;
              } else if (type == FileSystemEntityType.directory) {
                Directory(path).deleteSync(recursive: true);
              }
            } on Object {
              // 忽略
            }
          }
        }
      }
    }
    if (prune) await _pruneTrashDirs(root);
    return articles;
  }

  /// 回收站里删过东西之后，把空掉的桶目录收掉。
  Future<void> _pruneTrashDirs(Directory root) async {
    final trash = Directory(p.join(root.path, '.trash'));
    if (!trash.existsSync()) return;
    for (final child in trash.listSync(followLinks: false)) {
      if (child is! Directory) continue;
      await _pruneEmptyDirs(child, trash);
    }
  }

  Future<void> _pruneEmptyDirs(Directory dir, Directory stopAt) async {
    try {
      if (!await dir.exists()) return;
      if (dir.listSync(followLinks: false).isNotEmpty) return;
      if (p.equals(dir.path, stopAt.path)) return;
      final parent = dir.parent;
      await dir.delete();
      if (!p.equals(parent.path, stopAt.path)) {
        await _pruneEmptyDirs(parent, stopAt);
      }
    } on FileSystemException {
      // 空目录收不掉不影响功能。
    }
  }

  /// 远端把它删了：移到 `.trash/<时间戳>/` 下，和本机删除一样能找回。
  Future<void> _moveToTrash(Directory root, String rel, File file) async {
    final stamp = _trashStamp();
    var bucket = p.normalize(p.join(root.path, '.trash', stamp));
    var attempt = 2;
    while (Directory(bucket).existsSync()) {
      bucket = p.normalize(p.join(root.path, '.trash', '$stamp -$attempt'));
      attempt++;
    }
    final target = File(p.normalize(p.join(bucket, rel.replaceAll('/', p.separator))));
    try {
      await target.parent.create(recursive: true);
      await file.rename(target.path);
    } on Object {
      // 挪不动就直接删：同步的目标是两端一致，不能因为一个文件卡住整趟。
      try {
        await file.delete();
      } on Object {
        // 忽略
      }
    }
  }

  String _trashStamp() {
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${now.year}-${two(now.month)}-${two(now.day)} '
        '${two(now.hour)}${two(now.minute)}';
  }
}
