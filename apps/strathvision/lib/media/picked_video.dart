import 'dart:io';

import 'package:flutter/services.dart' show MissingPluginException;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// iOS Photos picks are temporary exports. Own a durable copy before saving
/// their path in a project; other platforms keep their original references.
Future<String> retainPickedVideo(
  String path, {
  bool? onIOS,
  Future<Directory> Function()? supportDirectory,
  Future<void> Function(File source, File destination)? copy,
}) async {
  if (!(onIOS ?? Platform.isIOS)) return path;
  final source = File(path);
  // Retain every iOS picker export rather than infer its lifetime from a path.
  // path_provider's "temporary" directory is Library/Caches on iOS, while
  // file_picker uses NSTemporaryDirectory; they are not interchangeable.
  final support = await (supportDirectory ?? getApplicationSupportDirectory)();
  final imports = Directory(p.join(support.path, 'imported_clips'));
  await imports.create(recursive: true);
  final directory = await imports.createTemp('clip-');
  final destination = File(p.join(directory.path, p.basename(path)));
  try {
    if (copy == null) {
      await source.copy(destination.path);
    } else {
      await copy(source, destination);
    }
    return destination.path;
  } catch (_) {
    // A failed copy must never become a saved clip or leave partial video data.
    try {
      await directory.delete(recursive: true);
    } on FileSystemException {
      // Preserve the original copy failure if cleanup itself is unavailable.
    }
    rethrow;
  }
}

String _normalizeClipPath(String path) {
  var resolved = path;
  try {
    resolved = File(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    // Fall back to lexical normalization when the path does not exist on disk.
  }
  final normalized = p.posix.normalize(resolved);
  return normalized.startsWith('/private/var/')
      ? normalized.substring('/private'.length)
      : normalized;
}

/// Removes `imported_clips/clip-*` directories that are no longer referenced
/// by any saved project. Returns the count of deleted directories.
Future<int> pruneOrphanedImportedClips(
  Iterable<String> referencedPaths, {
  Future<Directory> Function()? supportDirectory,
}) async {
  final Directory support;
  try {
    support = await (supportDirectory ?? getApplicationSupportDirectory)();
  } on MissingPluginException {
    return 0;
  }
  final imports = Directory(p.join(support.path, 'imported_clips'));
  if (!await imports.exists()) return 0;

  final referenced = {
    for (final path in referencedPaths)
      if (path.isNotEmpty) _normalizeClipPath(path),
  };

  var deleted = 0;
  try {
    await for (final entity in imports.list()) {
      if (entity is! Directory ||
          !p.basename(entity.path).startsWith('clip-')) {
        continue;
      }
      var keep = false;
      try {
        await for (final child in entity.list(recursive: true)) {
          if (child is File &&
              referenced.contains(_normalizeClipPath(child.path))) {
            keep = true;
            break;
          }
        }
      } on FileSystemException {
        continue;
      }
      if (keep) continue;
      try {
        await entity.delete(recursive: true);
        deleted++;
      } on FileSystemException {
        // Leave locked or inaccessible entries and continue pruning others.
      }
    }
  } on FileSystemException {
    return deleted;
  }
  return deleted;
}
