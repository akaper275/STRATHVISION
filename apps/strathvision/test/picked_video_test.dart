import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:strathvision/media/picked_video.dart';

void main() {
  late Directory root, temporary, support;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('sv-picked-video-');
    temporary = await Directory(p.join(root.path, 'temporary')).create();
    support = Directory(p.join(root.path, 'support'));
  });
  tearDown(() => root.delete(recursive: true));

  Future<String> retain(
    String path, {
    bool onIOS = true,
    Future<void> Function(File, File)? copy,
  }) => retainPickedVideo(
    path,
    onIOS: onIOS,
    supportDirectory: () async => support,
    copy: copy,
  );

  test('iOS picked bytes survive removal of the temporary export', () async {
    final source = await File(p.join(temporary.path, 'swing.MOV'))
        .writeAsBytes([0, 1, 2, 255, 42]);
    final retained = File(await retain(source.path));
    expect(p.isWithin(support.path, retained.path), isTrue);
    expect(p.basename(retained.path), 'swing.MOV');
    expect(await source.readAsBytes(), [0, 1, 2, 255, 42]);
    await temporary.delete(recursive: true);
    expect(await retained.readAsBytes(), [0, 1, 2, 255, 42]);
  });

  test('same-name picks keep separate durable contents', () async {
    final source = File(p.join(temporary.path, 'swing.MOV'));
    await source.writeAsBytes([1]);
    final first = File(await retain(source.path));
    await source.writeAsBytes([2]);
    final second = File(await retain(source.path));
    expect(second.path, isNot(first.path));
    expect(await first.readAsBytes(), [1]);
    expect(await second.readAsBytes(), [2]);
  });

  test(
    'desktop paths remain unchanged without resolving app storage',
    () async {
      final source = await File(p.join(temporary.path, 'swing.MOV'))
          .writeAsBytes([1]);
      expect(await retain(source.path, onIOS: false), source.path);
      final original = await File(p.join(root.path, 'original.MOV'))
          .writeAsBytes([2]);
      expect(await retain(original.path, onIOS: false), original.path);
      expect(await support.exists(), isFalse);
    },
  );

  test(
    'iOS picks are retained regardless of picker export directory',
    () async {
      final source = await File(p.join(root.path, 'other-export.MOV'))
          .writeAsBytes([2]);
      final retained = File(await retain(source.path));
      expect(p.isWithin(support.path, retained.path), isTrue);
      await source.delete();
      expect(await retained.readAsBytes(), [2]);
    },
  );

  test(
    'picker path aliases retain the same bytes',
    () async {
      final source = await File(p.join(temporary.path, 'swing.MOV'))
          .writeAsBytes([3]);
      final alias = await Link(p.join(root.path, 'alias'))
          .create(temporary.path);
      final retained = File(await retain(p.join(alias.path, 'swing.MOV')));
      expect(retained.path, isNot(source.path));
      expect(p.isWithin(support.path, retained.path), isTrue);
      expect(await retained.readAsBytes(), [3]);
    },
    skip: Platform.isWindows
        ? 'Windows links require optional privileges.'
        : false,
  );

  test(
    'failed copies remove their partial destination and preserve source',
    () async {
      final source = await File(p.join(temporary.path, 'swing.MOV'))
          .writeAsBytes([1, 2, 3]);
      final failure = FileSystemException('simulated full disk');
      await expectLater(
        retain(
          source.path,
          copy: (_, destination) async {
            await destination.writeAsBytes([1]);
            throw failure;
          },
        ),
        throwsA(same(failure)),
      );
      expect(await source.readAsBytes(), [1, 2, 3]);
      expect(
        await Directory(p.join(support.path, 'imported_clips')).list().toList(),
        isEmpty,
      );
    },
  );

  group('pruneOrphanedImportedClips', () {
    test('returns 0 when imported_clips does not exist', () async {
      final deleted = await pruneOrphanedImportedClips(
        const ['/some/path.MOV'],
        supportDirectory: () async => support,
      );
      expect(deleted, 0);
    });

    test('deletes unreferenced clip-* dirs and keeps referenced ones', () async {
      final imports = await Directory(
        p.join(support.path, 'imported_clips'),
      ).create(recursive: true);
      final keepDir = await Directory(p.join(imports.path, 'clip-keep')).create();
      final keepFile = await File(
        p.join(keepDir.path, 'swing.MOV'),
      ).writeAsBytes([1, 2]);
      final orphanDir = await Directory(
        p.join(imports.path, 'clip-orphan'),
      ).create();
      await File(p.join(orphanDir.path, 'old.MOV')).writeAsBytes([3, 4]);
      final emptyOrphan = await Directory(
        p.join(imports.path, 'clip-empty'),
      ).create();
      final unrelatedDir = await Directory(
        p.join(imports.path, 'other-folder'),
      ).create();

      final deleted = await pruneOrphanedImportedClips(
        [p.join(keepDir.path, '.', 'swing.MOV')],
        supportDirectory: () async => support,
      );

      expect(deleted, 2);
      expect(await keepDir.exists(), isTrue);
      expect(await keepFile.exists(), isTrue);
      expect(await orphanDir.exists(), isFalse);
      expect(await emptyOrphan.exists(), isFalse);
      expect(await unrelatedDir.exists(), isTrue);
    });

    test('handles /private/var prefix normalization', () async {
      final imports = await Directory(
        p.join(support.path, 'imported_clips'),
      ).create(recursive: true);
      final keepDir = await Directory(p.join(imports.path, 'clip-ios')).create();
      final keepFile = await File(
        p.join(keepDir.path, 'clip.MOV'),
      ).writeAsBytes([9]);
      final privateAlias = '/private${keepFile.path}';
      // Also verify pruning works cleanly with non-matching /private/var path.
      final deleted = await pruneOrphanedImportedClips(
        [privateAlias],
        supportDirectory: () async => support,
      );
      // Note: only strips `/private/var/` prefix (iOS sandbox alias), not `/private/tmp`.
      // On Linux temp paths (/tmp/...), `/private/tmp` is not a /private/var alias.
      if (keepFile.path.startsWith('/var/')) {
        expect(deleted, 0);
        expect(await keepDir.exists(), isTrue);
      } else {
        expect(deleted, 1);
      }
    });

    test(
      'preserves active clips when supportDirectory traverses a symlink',
      () async {
        final realSupport = await Directory(
          p.join(root.path, 'real_support'),
        ).create();
        final linkSupport = await Link(
          p.join(root.path, 'link_support'),
        ).create(realSupport.path);
        final src = await File(
          p.join(temporary.path, 'swing.MOV'),
        ).writeAsBytes([1, 2, 3]);
        final orphanSrc = await File(
          p.join(temporary.path, 'orphan.MOV'),
        ).writeAsBytes([4, 5, 6]);

        final activeViaLink = await retainPickedVideo(
          src.path,
          onIOS: true,
          supportDirectory: () async => Directory(linkSupport.path),
        );
        final orphan = await retainPickedVideo(
          orphanSrc.path,
          onIOS: true,
          supportDirectory: () async => Directory(linkSupport.path),
        );

        final canonicalActive = File(activeViaLink).resolveSymbolicLinksSync();
        final deleted = await pruneOrphanedImportedClips(
          [canonicalActive],
          supportDirectory: () async => Directory(linkSupport.path),
        );

        expect(deleted, 1);
        expect(await File(activeViaLink).exists(), isTrue);
        expect(await File(orphan).exists(), isFalse);
      },
      skip: Platform.isWindows
          ? 'Windows links require optional privileges.'
          : false,
    );
  });
}
