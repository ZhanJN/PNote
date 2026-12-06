import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pnote/notes/notes_paths.dart';
import 'package:pnote/notes/notes_sync.dart';
import 'package:pnote/sync/hlc.dart';
import 'package:pnote/sync/notes_channel.dart';

/// 笔记同步的「文件那一侧」：打版本、判胜负、落删除。
///
/// 这些用例不碰网络，只碰两个临时目录 —— 网络那一段由
/// test/sync_notes_roundtrip_test.dart 覆盖。
void main() {
  late Directory root;
  late HlcClock clock;
  var persisted = 0;

  NotesSync makeSync() => NotesSync(
        clock: clock,
        persistClock: () async => persisted++,
        rootOf: () async => root,
      );

  File write(String rel, String content) {
    final file = File(p.join(root.path, rel));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
    return file;
  }

  setUp(() {
    root = Directory.systemTemp.createTempSync('pnote_notesync_');
    clock = HlcClock(deviceId: 'devA');
    persisted = 0;
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  test('第一次扫描给每个文件打版本，再次扫描不变就不动版本', () async {
    write('2026/11/a.md', '# a');
    write('2026/11/a.md.assets/x.png', 'PNG');

    final sync = makeSync();
    final first = await sync.scan();
    expect(first.files.keys.toList()..sort(),
        ['2026/11/a.md', '2026/11/a.md.assets/x.png']);
    final ip = first.files['2026/11/a.md']!.hlc;

    final second = await sync.scan();
    expect(second.files['2026/11/a.md']!.hlc, ip,
        reason: '内容没变，版本不应该推进');
  });

  test('改了内容才推进版本，并记住新的指纹', () async {
    write('2026/11/a.md', '# a');
    final sync = makeSync();
    final first = await sync.scan();
    final before = first.files['2026/11/a.md']!;

    write('2026/11/a.md', '# a\n\n改过了');
    final second = await sync.scan();
    final after = second.files['2026/11/a.md']!;

    expect(after.hlc > before.hlc, isTrue);
    expect(after.sha, isNot(before.sha));
  });

  test('删掉文件留下墓碑，且不会在下一轮被自己复活', () async {
    final file = write('2026/11/a.md', '# a');
    final sync = makeSync();
    await sync.scan();

    file.deleteSync();
    final state = await sync.scan();
    expect(state.files.containsKey('2026/11/a.md'), isFalse);
    expect(state.deleted.containsKey('2026/11/a.md'), isTrue);

    final again = await sync.scan();
    expect(again.deleted.containsKey('2026/11/a.md'), isTrue);
    expect(again.files, isEmpty);
  });

  test('墓碑必须晚于被删掉的那个版本（对端时钟快也能一次删掉，1.66.3）', () async {
    final file = write('2026/11/a.md', '# a');
    final sync = makeSync();
    await sync.scan();

    // 模拟「上一次同步拿到的版本来自一台快 5 分钟的设备」：只按本机时钟打
    // 墓碑会输给这个版本，对端第一趟不删、第二趟（收到对方时钟后）才删。
    final future = Hlc(
      DateTime.now().millisecondsSinceEpoch + 5 * 60 * 1000,
      0,
      'devB',
    );
    final stateFile = File(p.join(root.path, kSyncStateFileName));
    final raw = jsonDecode(stateFile.readAsStringSync()) as Map<String, Object?>;
    final filesJson = Map<String, Object?>.from(raw['files']! as Map);
    final entry = Map<String, Object?>.from(
      filesJson['2026/11/a.md']! as Map,
    );
    entry['hlc'] = future.toJson();
    filesJson['2026/11/a.md'] = entry;
    raw['files'] = filesJson;
    stateFile.writeAsStringSync(jsonEncode(raw));

    file.deleteSync();
    final state = await sync.scan();
    expect(state.deleted['2026/11/a.md']! > future, isTrue,
        reason: '墓碑小于对端已知版本时，对端会把它当成旧消息不删');
  });

  test('.trash 与点文件不参与同步', () async {
    write('.trash/2026-11-24 0100/a.md', '# 删掉的');
    write('.order.json', '{}');
    write('2026/11/b.md', '# b');

    final state = await makeSync().scan();
    expect(state.files.keys.toList(), ['2026/11/b.md']);
  });

  test('wantFrom 只挑「远端更新或本机没有」的路径', () {
    final older = Hlc(100, 0, 'x');
    final newer = Hlc(200, 0, 'x');
    final local = NotesSyncState(files: {
      'same.md': NoteVersion(hlc: newer, sha: 's', size: 1),
      'stale.md': NoteVersion(hlc: older, sha: 's', size: 1),
    }, deleted: {
      'gone.md': newer,
    });
    final remote = NotesSyncState(files: {
      'same.md': NoteVersion(hlc: older, sha: 's', size: 1),
      'stale.md': NoteVersion(hlc: newer, sha: 's', size: 1),
      'new.md': NoteVersion(hlc: older, sha: 's', size: 1),
      'gone.md': NoteVersion(hlc: older, sha: 's', size: 1),
    });

    expect(local.wantFrom(remote), ['new.md', 'stale.md']);
  });

  test('应用远端内容：新的覆盖旧的，旧的被跳过', () async {
    write('2026/11/a.md', '本地版');
    final sync = makeSync();
    await sync.scan();
    final local = await sync.readState();
    final localHlc = local.files['2026/11/a.md']!.hlc;

    final oldBlob = NoteBlob(
      path: '2026/11/a.md',
      hlc: Hlc(localHlc.ms - 1000, 0, 'devB'),
      sha: 'x',
      bytes: utf8.encode('远端旧版'),
    );
    final skip = await sync.apply(const NotesSyncState(), [oldBlob]);
    expect(skip.skippedOld, 1);
    expect(File(p.join(root.path, '2026/11/a.md')).readAsStringSync(), '本地版');

    final newBlob = NoteBlob(
      path: '2026/11/a.md',
      hlc: Hlc(localHlc.ms + 1000, 0, 'devB'),
      sha: 'y',
      bytes: utf8.encode('远端新版'),
    );
    final report = await sync.apply(const NotesSyncState(), [newBlob]);
    expect(report.written, 1);
    expect(File(p.join(root.path, '2026/11/a.md')).readAsStringSync(), '远端新版');

    final after = await sync.readState();
    expect(after.files['2026/11/a.md']!.sha, fnv1a64(utf8.encode('远端新版')));
  });

  test('远端的删除会把文件挪进 .trash，而不是直接抹掉', () async {
    write('2026/11/a.md', '# a');
    final sync = makeSync();
    await sync.scan();

    final mine = (await sync.readState()).files['2026/11/a.md']!;
    final tomb = Hlc(mine.hlc.ms + 500, 0, 'devB');
    final report = await sync.apply(
      NotesSyncState(deleted: {'2026/11/a.md': tomb}),
      const [],
    );

    expect(report.deleted, 1);
    expect(File(p.join(root.path, '2026/11/a.md')).existsSync(), isFalse);
    final trashed = Directory(p.join(root.path, '.trash'))
        .listSync(recursive: true)
        .whereType<File>()
        .toList();
    expect(trashed.length, 1);
    expect(trashed.single.readAsStringSync(), '# a');
  });

  test('.sync.json 坏掉时按「没有版本」处理，库仍能打开', () async {
    write('2026/11/a.md', '# a');
    File(p.join(root.path, kSyncStateFileName)).writeAsStringSync('{ 坏掉的');

    final sync = makeSync();
    final state = await sync.readState();
    expect(state.files, isEmpty);

    final scanned = await sync.scan();
    expect(scanned.files.containsKey('2026/11/a.md'), isTrue);
  });

  test('扫描会推进时钟并落库（persistClock 被调用）', () async {
    write('2026/11/a.md', '# a');
    final sync = makeSync();
    await sync.scan();
    expect(persisted, greaterThan(0));

    final before = persisted;
    await sync.scan();
    expect(persisted, before, reason: '没有变化就不该再写时钟');
  });

  test('彻底删除的暂存清单会变成 purged 记录，并清掉同名墓碑（1.49）', () async {
    write('2026/11/2026-11-24 0200 a.md', '# a');
    final sync = makeSync();
    await sync.scan();

    // 模拟「回收站里彻底删除」：文件已经没了，只留下暂存清单。
    File(p.join(root.path, '2026/11/2026-11-24 0200 a.md')).deleteSync();
    File(p.join(root.path, kPurgeQueueFileName))
        .writeAsStringSync(jsonEncode(['2026-11-24 0200 a.md']));

    final state = await sync.scan();
    expect(state.purged.keys, contains('2026-11-24 0200 a.md'));
    expect(state.deleted, isEmpty, reason: '彻底删了就不该再留一条「进回收站」的墓碑');
    expect(File(p.join(root.path, kPurgeQueueFileName)).existsSync(), isFalse,
        reason: '清单读一次就删掉，别重复处理');
  });

  test('对端彻底删除后，本机的正文与回收站副本一起消失（1.49）', () async {
    write('2026/11/2026-11-24 0200 a.md', '# a');
    write('2026/11/2026-11-24 0200 a.assets/图.png', 'PNG');
    final sync = makeSync();
    await sync.scan();

    // 先模拟「本机也删过它」：挪进回收站。
    final stamp = Hlc(DateTime.now().millisecondsSinceEpoch + 1000, 0, 'devB');
    await sync.apply(
      NotesSyncState(deleted: {'2026/11/2026-11-24 0200 a.md': stamp}),
      const [],
    );
    expect(
      Directory(p.join(root.path, '.trash')).existsSync(),
      isTrue,
      reason: '前置条件：回收站里应该有一份',
    );

    final purge = Hlc(stamp.ms + 1000, 0, 'devB');
    final report = await sync.apply(
      NotesSyncState(purged: {'2026-11-24 0200 a.md': purge}),
      const [],
    );

    expect(report.purged, 1);
    final left = Directory(root.path)
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.contains('2026-11-24 0200 a'))
        .toList();
    expect(left, isEmpty, reason: '正文、素材、回收站副本都应该没了');
    expect((await sync.readState()).purged.keys, contains('2026-11-24 0200 a.md'));
  });

  test('彻底删除过的路径不会再被 wantFrom 拉回来（1.49）', () {
    final state = NotesSyncState(purged: {'a.md': Hlc(100, 0, 'devA')});
    final remote = NotesSyncState(
      files: {'2026/11/a.md': NoteVersion(hlc: Hlc(90, 0, 'devB'), sha: 'x', size: 1)},
    );
    expect(state.wantFrom(remote), isEmpty);
    expect(remote.wantFrom(state), isEmpty, reason: '对端的彻底删除同样拦住拉取');
  });

  test('墓碑比内容旧时不再拦：彻底删除后重新导入的同名笔记能被拉回来（1.66.5）',
      () async {
    final sync = makeSync();
    final old = Hlc(DateTime.now().millisecondsSinceEpoch - 3600000, 0, 'devA');
    File(p.join(root.path, kSyncStateFileName)).writeAsStringSync(jsonEncode({
      'files': <String, Object?>{},
      'deleted': <String, Object?>{},
      'purged': {'导入/日记/a.md': old.toJson()},
    }));
    final blob = NoteBlob(
      path: '导入/日记/a.md',
      hlc: Hlc(old.ms + 1000, 0, 'devB'),
      sha: 'x',
      bytes: utf8.encode('# a'),
    );

    final report = await sync.apply(const NotesSyncState(), [blob]);

    expect(report.written, 1);
    expect(report.skippedOld, 0);
    expect(File(p.join(root.path, '导入/日记/a.md')).readAsStringSync(), '# a');
    expect(
      (await sync.readState()).purged.containsKey('导入/日记/a.md'),
      isFalse,
      reason: '内容比墓碑新，撤销彻底删除',
    );
  });

  test('墓碑更新时仍然拦住内容（1.66.5）', () async {
    final sync = makeSync();
    final purge = Hlc(DateTime.now().millisecondsSinceEpoch, 0, 'devA');
    File(p.join(root.path, kSyncStateFileName)).writeAsStringSync(jsonEncode({
      'files': <String, Object?>{},
      'deleted': <String, Object?>{},
      'purged': {'导入/日记/b.md': purge.toJson()},
    }));
    final blob = NoteBlob(
      path: '导入/日记/b.md',
      hlc: Hlc(purge.ms - 1000, 0, 'devB'),
      sha: 'x',
      bytes: utf8.encode('# b'),
    );

    final report = await sync.apply(const NotesSyncState(), [blob]);

    expect(report.written, 0);
    expect(File(p.join(root.path, '导入/日记/b.md')).existsSync(), isFalse);
  });

  test('超过上限的文件不读出来，并计入 skippedLarge（1.66.3）', () async {
    write('big.md', 'x');
    final hlc = Hlc(100, 0, 'devA');
    File(p.join(root.path, kSyncStateFileName)).writeAsStringSync(jsonEncode({
      'files': {
        'big.md': {
          'hlc': hlc.toJson(),
          'sha': 'x',
          'size': kMaxSyncFileBytes + 1,
        },
      },
      'deleted': <String, Object?>{},
      'purged': <String, Object?>{},
    }));

    final read = await makeSync().readBlobs(['big.md']);
    expect(read.blobs, isEmpty);
    expect(read.skippedLarge, 1);
  });

  test('远端路径带 .. 时不会写出库外（1.66.3）', () async {
    final sync = makeSync();
    await sync.scan();
    final blob = NoteBlob(
      path: '../pnote_escape_probe.md',
      hlc: Hlc(100, 0, 'devB'),
      sha: 'x',
      bytes: utf8.encode('# 不该落盘'),
    );
    final report = await sync.apply(const NotesSyncState(), [blob]);
    expect(report.written, 0);
    expect(report.skippedUnsafe, 1);
    expect(
      File(p.join(root.parent.path, 'pnote_escape_probe.md')).existsSync(),
      isFalse,
    );

    final deleted = await sync.apply(
      NotesSyncState(deleted: {'../pnote_escape_probe.md': Hlc(200, 0, 'devB')}),
      const [],
    );
    expect(deleted.skippedUnsafe, 1);
  });

  test('彻底删除只抹相对路径那一篇，不误删别处同名笔记（1.66.3）', () async {
    write('A/2026-11-24 0200 同名.md', '# A');
    write('B/2026-11-24 0200 同名.md', '# B');
    final sync = makeSync();
    await sync.scan();

    final report = await sync.apply(
      NotesSyncState(
        purged: {'A/2026-11-24 0200 同名.md': clock.send()},
      ),
      const [],
    );

    expect(report.purged, 1);
    expect(
      File(p.join(root.path, 'A/2026-11-24 0200 同名.md')).existsSync(),
      isFalse,
    );
    expect(
      File(p.join(root.path, 'B/2026-11-24 0200 同名.md')).existsSync(),
      isTrue,
      reason: '另一个目录里的同名笔记不该被牵连',
    );
  });

  test('整库突然扫空时拒绝同步，不写墓碑（1.66.3 数据保护）', () async {
    for (var i = 0; i < kMinFilesForEmptyGuard + 2; i++) {
      write('2026/11/note$i.md', '# note $i');
    }
    final sync = makeSync();
    final first = await sync.scan();
    expect(first.files.length, kMinFilesForEmptyGuard + 2);

    // 模拟库目录被清空（换盘、外部工具搬走、误操作）。
    for (final name in first.files.keys) {
      File(p.join(root.path, name)).deleteSync();
    }

    await expectLater(sync.scan(), throwsA(isA<NotesSyncException>()));

    // 元信息必须原样保留：再扫一次仍然报错，而不是把对端笔记标成删除。
    final stateFile = File(p.join(root.path, kSyncStateFileName));
    final raw = jsonDecode(stateFile.readAsStringSync()) as Map<String, Object?>;
    expect((raw['files'] as Map).length, kMinFilesForEmptyGuard + 2);
    expect((raw['deleted'] as Map).isEmpty, isTrue);

    // 文件回来了就能继续正常扫描。
    write('2026/11/note0.md', '# note 0');
    final again = await sync.scan();
    expect(again.files, isNotEmpty);
  });

  test('只删掉少量文件（没到门槛）仍按普通删除处理', () async {
    write('2026/11/a.md', '# a');
    write('2026/11/b.md', '# b');
    final sync = makeSync();
    await sync.scan();

    File(p.join(root.path, '2026/11/a.md')).deleteSync();
    File(p.join(root.path, '2026/11/b.md')).deleteSync();

    final state = await sync.scan();
    expect(state.deleted.containsKey('2026/11/a.md'), isTrue);
    expect(state.deleted.containsKey('2026/11/b.md'), isTrue);
  });

  test('1.66.4 对端删除落盘之后才发 changes（界面刷新不再早于删除）', () async {
    write('2026/11/x.md', '# x');
    final sync = makeSync();
    await sync.scan();

    final events = <void>[];
    final sub = sync.changes.listen(events.add);
    addTearDown(sub.cancel);
    addTearDown(sync.dispose);

    // 对端墓碑比本机版本新 → 真的挪进回收站。
    final tomb = clock.send();
    final report = await sync
        .apply(NotesSyncState(deleted: {'2026/11/x.md': tomb}), const []);
    await Future<void>.delayed(Duration.zero);

    expect(report.deleted, 1);
    expect(File(p.join(root.path, '2026/11/x.md')).existsSync(), isFalse);
    expect(events.length, 1);

    // 没有实际改动的 apply 不发事件（不会引起界面无谓刷新）。
    await sync.apply(const NotesSyncState(), const []);
    await Future<void>.delayed(Duration.zero);
    expect(events.length, 1);
  });

  test('1.66.4 一次推来大批彻底删除：整批擦除，回收站副本也清掉', () async {
    const count = 40;
    final rels = <String>[];
    for (var i = 0; i < count; i++) {
      final rel = '导入/批量/${i.toString().padLeft(3, '0')}.md';
      final id = rel.substring(0, rel.length - 3);
      write(rel, '# 第 $i 篇');
      write('$id.assets/p.png', 'PNG$i');
      // 回收站里再放一份同路径副本：模拟以前删过、还没彻底删的。
      write('.trash/2026-12-05 1200 -$i/$rel', '# 第 $i 篇');
      rels.add(rel);
    }
    final sync = makeSync();
    await sync.scan();

    final purged = <String, Hlc>{};
    for (final rel in rels) {
      purged[rel] = clock.send();
    }
    final report = await sync.apply(NotesSyncState(purged: purged), const []);

    expect(report.purged, greaterThanOrEqualTo(count));
    for (final rel in rels) {
      final id = rel.substring(0, rel.length - 3);
      expect(File(p.join(root.path, rel)).existsSync(), isFalse);
      expect(Directory(p.join(root.path, '$id.assets')).existsSync(), isFalse);
    }
    // 桶里的同路径副本也删掉（只留下被收空的目录）。
    final trash = Directory(p.join(root.path, '.trash'));
    if (trash.existsSync()) {
      expect(trash.listSync(recursive: true).whereType<File>(), isEmpty);
    }
  });

  test('1.66.5 对端回传的彻底删除，不会抹掉删除之后新建的同路径笔记', () async {
    // 场景：很久以前清空过回收站；后来同一个路径又被导入/新建了一篇。
    // 对端把自己的 purged 原样回传时，不能把新笔记当成要彻底删除的东西。
    final file = write('2026/11/重新写.md', '# 重新写\n\n新内容');
    final sync = makeSync();
    final state = await sync.scan();
    final version = state.files['2026/11/重新写.md']!.hlc;

    final old = Hlc(version.ms - 3600000, 0, 'phone');
    final report = await sync.apply(
      NotesSyncState(purged: {'2026/11/重新写.md': old}),
      const [],
    );

    expect(report.purged, 0);
    expect(file.existsSync(), isTrue);
    final after = await sync.scan();
    expect(after.files.containsKey('2026/11/重新写.md'), isTrue);
    expect(after.purged.containsKey('2026/11/重新写.md'), isFalse,
        reason: '本机有更新的文件，旧的彻底删除记录应该被撤销');
  });

  test('1.66.5 彻底删除比本地版本新时仍然擦除', () async {
    final file = write('2026/11/旧.md', '# 旧');
    final sync = makeSync();
    final state = await sync.scan();
    final version = state.files['2026/11/旧.md']!.hlc;

    final newer = Hlc(version.ms + 5000, version.c + 1, 'phone');
    final report = await sync.apply(
      NotesSyncState(purged: {'2026/11/旧.md': newer}),
      const [],
    );

    expect(report.purged, greaterThanOrEqualTo(1));
    expect(file.existsSync(), isFalse);
  });
}
