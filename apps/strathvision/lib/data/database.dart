import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:analysis_engine/analysis_engine.dart' show ComparisonResult;

import '../profiles/profile_package.dart';
import '../workspace/project.dart';
import '../workspace/workspace_controller.dart';
import 'stored_paths.dart';

part 'database.g.dart';

/// Installed profile metadata. Phase 1 stores metadata only.
@DataClassName('ProfileRow')
class Profiles extends Table {
  TextColumn get profileId => text()();
  IntColumn get version => integer()();
  TextColumn get coachName => text()();
  TextColumn get packId => text()();
  TextColumn get eventId => text()();
  TextColumn get metricSchemaVersion => text()();
  DateTimeColumn get createdAt => dateTime()();
  IntColumn get sourceClipCount => integer()();
  IntColumn get metricCount => integer()();
  BoolColumn get minClipsMet => boolean()();
  BoolColumn get selfConsistencyPassed => boolean()();
  TextColumn get sourcePath => text()();
  DateTimeColumn get importedAt => dateTime()();

  // Profile versions are non-mutating: each (id, version) is its own row.
  @override
  Set<Column> get primaryKey => {profileId, version};
}

/// Projects stored as the exact INTERFACES.md Project JSON.
@DataClassName('ProjectRow')
class ProjectRows extends Table {
  TextColumn get projectId => text()();
  TextColumn get name => text()();
  TextColumn get json => text()();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {projectId};
}

/// Comparison Results kept for later drift (Phase 5 task 4). `json` is the
/// exact INTERFACES.md Comparison Result.
@DataClassName('ComparisonRow')
class ComparisonRows extends Table {
  TextColumn get resultId => text()();
  TextColumn get projectId => text()();
  TextColumn get clipId => text()();
  TextColumn get profileId => text()();
  IntColumn get profileVersion => integer()();
  RealColumn get overallScore => real()();
  TextColumn get json => text()();
  DateTimeColumn get createdAt => dateTime()();

  @override
  Set<Column> get primaryKey => {resultId};
}

/// Small app settings (for example the active pack/event).
@DataClassName('SettingRow')
class Settings extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

@DriftDatabase(tables: [Profiles, ProjectRows, ComparisonRows, Settings])
class AppDatabase extends _$AppDatabase implements ProjectStore {
  AppDatabase([
    QueryExecutor? executor,
    StoredPaths? storedPaths,
    Future<Directory> Function()? supportDirectory,
  ]) : _storedPaths = storedPaths ?? StoredPaths(),
       _supportDirectory = supportDirectory,
       super(
         executor ??
             driftDatabase(
               name: 'strathvision',
               native: const DriftNativeOptions(
                 databaseDirectory: getApplicationSupportDirectory,
               ),
             ),
       );

  final StoredPaths _storedPaths;
  final Future<Directory> Function()? _supportDirectory;

  Future<Directory?> _resolveSupportDirectory() async {
    try {
      return await (_supportDirectory ?? getApplicationSupportDirectory)();
    } on MissingPluginException {
      return null;
    }
  }

  String _normalizedPath(String path) {
    final normalized = p.posix.normalize(path);
    return normalized.startsWith('/private/var/')
        ? normalized.substring('/private'.length)
        : normalized;
  }

  Future<Project> _mapPaths(
    Project project,
    Future<String> Function(String) map,
  ) async => project.copyWith(
    clips: [
      for (final clip in project.clips)
        Clip(
          clipId: clip.clipId,
          path: await map(clip.path),
          displayName: clip.displayName,
          addedAt: clip.addedAt,
          athlete: clip.athlete,
        ),
    ],
  );

  Future<Project> _readProject(ProjectRow row) => _mapPaths(
    Project.fromJson(jsonDecode(row.json) as Map<String, Object?>),
    _storedPaths.decode,
  );

  Future<ProfileRow> _readProfile(ProfileRow row) async =>
      row.copyWith(sourcePath: await _storedPaths.decode(row.sourcePath));

  @override
  int get schemaVersion => 4;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) => m.createAll(),
    onUpgrade: (m, from, to) async {
      if (from < 2) await m.createTable(projectRows);
      if (from < 3) await m.createTable(comparisonRows);
      if (from < 4) await m.createTable(settings);
    },
  );

  // ---- projects -----------------------------------------------------------

  @override
  Future<void> saveProject(Project project) async {
    final stored = await _mapPaths(project, _storedPaths.encode);
    await into(projectRows).insertOnConflictUpdate(
      ProjectRowsCompanion.insert(
        projectId: project.projectId,
        name: project.name,
        json: jsonEncode(stored.toJson()),
        updatedAt: DateTime.now(),
      ),
    );
  }

  Future<Project?> loadProject(String projectId) async {
    final row = await (select(
      projectRows,
    )..where((t) => t.projectId.equals(projectId))).getSingleOrNull();
    return row == null ? null : _readProject(row);
  }

  Future<void> renameProject(String projectId, String newName) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) return;
    await transaction(() async {
      final row = await (select(
        projectRows,
      )..where((t) => t.projectId.equals(projectId))).getSingleOrNull();
      if (row == null) return;
      try {
        final project = await _readProject(row);
        await saveProject(project.copyWith(name: trimmed));
      } on FormatException {
        await (update(
          projectRows,
        )..where((t) => t.projectId.equals(projectId))).write(
          ProjectRowsCompanion(
            name: Value(trimmed),
            updatedAt: Value(DateTime.now()),
          ),
        );
      }
    });
  }

  Future<void> deleteProject(String projectId) => transaction(() async {
    await (delete(
      projectRows,
    )..where((t) => t.projectId.equals(projectId))).go();
    await (delete(
      comparisonRows,
    )..where((t) => t.projectId.equals(projectId))).go();
    await (delete(
      settings,
    )..where((t) => t.key.equals('review.presentation.v1:$projectId'))).go();
  });

  /// Resolved local paths; raw table JSON is the private storage representation.
  Future<List<Project>> allProjects() async => [
    for (final row in await select(projectRows).get()) await _readProject(row),
  ];

  Stream<List<ProjectRow>> watchProjects() =>
      (select(
        projectRows,
      )..orderBy([(t) => OrderingTerm.desc(t.updatedAt)])).watch().asyncMap(
        (rows) async => [
          for (final row in rows) await _readProjectListing(row),
        ],
      );

  Future<ProjectRow> _readProjectListing(ProjectRow row) async {
    try {
      return row.copyWith(json: jsonEncode((await _readProject(row)).toJson()));
    } on FormatException {
      // A damaged project must not hide the rest of the footage library.
      return row;
    } on TypeError {
      return row;
    }
  }

  /// Every red/green mark, across projects, on clips at [path].
  Future<List<Mark>> marksForPath(
    String path, {
    String? packId,
    String? eventId,
    String? sourceSha256,
  }) async {
    final out = <Mark>[];
    for (final project in await allProjects()) {
      final ids = {
        for (final c in project.clips)
          if (c.path == path) c.clipId,
      };
      out.addAll(
        project.marks.where(
          (m) =>
              ids.contains(m.clipId) &&
              (packId == null || m.packId == packId) &&
              (eventId == null || m.eventId == eventId) &&
              (sourceSha256 == null || m.sourceSha256 == sourceSha256),
        ),
      );
    }
    return out;
  }

  // ---- settings -----------------------------------------------------------

  static const activeEventKey = 'active_event';

  Future<void> setSetting(String key, String value) => into(settings)
      .insertOnConflictUpdate(SettingsCompanion.insert(key: key, value: value));

  Stream<String?> watchSetting(String key) => (select(
    settings,
  )..where((t) => t.key.equals(key))).watchSingleOrNull().map((r) => r?.value);

  // ---- comparison results -------------------------------------------------

  Future<void> saveComparison({
    required String projectId,
    required ComparisonResult result,
    DateTime? at,
  }) => into(comparisonRows).insertOnConflictUpdate(
    ComparisonRowsCompanion.insert(
      resultId: result.resultId,
      projectId: projectId,
      clipId: result.clipId,
      profileId: result.profileId,
      profileVersion: result.profileVersion,
      overallScore: result.overallScore,
      json: jsonEncode(result.toJson()),
      createdAt: at ?? DateTime.now(),
    ),
  );

  /// Stored results for one profile, oldest first (the drift series).
  Future<List<ComparisonRow>> comparisonsForProfile(String profileId) =>
      (select(comparisonRows)
            ..where((t) => t.profileId.equals(profileId))
            ..orderBy([(t) => OrderingTerm.asc(t.createdAt)]))
          .get();

  // ---- profiles -----------------------------------------------------------

  Future<List<ProfileRow>> allProfiles() async => [
    for (final row
        in await (select(profiles)..orderBy([
              (t) => OrderingTerm.desc(t.importedAt),
              (t) => OrderingTerm.desc(t.version),
            ]))
            .get())
      await _readProfile(row),
  ];

  Stream<List<ProfileRow>> watchProfiles() =>
      (select(profiles)..orderBy([
            (t) => OrderingTerm.desc(t.importedAt),
            (t) => OrderingTerm.desc(t.version),
          ]))
          .watch()
          .asyncMap(
            (rows) async => [for (final row in rows) await _readProfile(row)],
          );

  /// Stores imported metadata. Re-importing the same id + version replaces the
  /// earlier row (the replace/keep/merge choice arrives with real packages).
  Future<void> saveProfile(
    ProfileMetadata m,
    String sourcePath, {
    DateTime? importedAt,
    bool replace = true,
  }) async {
    final row = ProfilesCompanion.insert(
      profileId: m.profileId,
      version: m.version,
      coachName: m.coachName,
      packId: m.packId,
      eventId: m.eventId,
      metricSchemaVersion: m.metricSchemaVersion,
      createdAt: m.createdAt,
      sourceClipCount: m.sourceClipCount,
      metricCount: m.metricCount,
      minClipsMet: m.minClipsMet,
      selfConsistencyPassed: m.selfConsistencyPassed,
      sourcePath: await _storedPaths.encode(sourcePath),
      importedAt: importedAt ?? DateTime.now(),
    );
    if (replace) {
      await into(profiles).insertOnConflictUpdate(row);
    } else {
      await into(profiles).insert(row);
    }
  }

  Future<void> renameProfile(
    String profileId,
    int version,
    String coachName,
  ) async {
    final trimmed = coachName.trim();
    if (trimmed.isEmpty) return;
    final decodedPath = await transaction(() async {
      final row =
          await (select(profiles)..where(
                (t) =>
                    t.profileId.equals(profileId) & t.version.equals(version),
              ))
              .getSingleOrNull();
      if (row == null) return null;
      await (update(profiles)..where(
            (t) => t.profileId.equals(profileId) & t.version.equals(version),
          ))
          .write(ProfilesCompanion(coachName: Value(trimmed)));
      return _storedPaths.decode(row.sourcePath);
    });
    if (decodedPath == null ||
        p.extension(decodedPath).toLowerCase() != '.zip') {
      return;
    }
    final support = await _resolveSupportDirectory();
    if (support == null) return;
    final profilesDir = _normalizedPath(p.join(support.path, 'profiles'));
    if (!p.posix.isWithin(profilesDir, _normalizedPath(decodedPath))) return;
    final file = File(decodedPath);
    if (!await file.exists()) return;

    final archive = ZipDecoder().decodeBytes(await file.readAsBytes());
    final hasManifest = archive.files.any(
      (f) => f.isFile && p.basename(f.name) == profileManifestName,
    );
    if (!hasManifest) return;

    final updated = Archive();
    for (final entry in archive.files) {
      if (!entry.isFile) {
        updated.add(ArchiveFile.directory(entry.name));
        continue;
      }
      final raw = entry.content as List<int>;
      if (p.basename(entry.name) == profileManifestName) {
        final json = Map<String, Object?>.from(
          jsonDecode(utf8.decode(raw)) as Map,
        );
        json['coach_name'] = trimmed;
        final encoded = utf8.encode(
          const JsonEncoder.withIndent('  ').convert(json),
        );
        updated.add(ArchiveFile.bytes(entry.name, encoded));
      } else {
        updated.add(ArchiveFile.bytes(entry.name, raw));
      }
    }

    final tmp = File(
      '$decodedPath.tmp-${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      await tmp.writeAsBytes(ZipEncoder().encode(updated), flush: true);
      await tmp.rename(decodedPath);
    } catch (_) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } on FileSystemException {
        // Ignore cleanup failure when preserving original write error.
      }
      rethrow;
    }
  }

  Future<void> deleteProfile(String profileId, int version) async {
    String? candidateToDelete;
    await transaction(() async {
      final row =
          await (select(profiles)..where(
                (t) =>
                    t.profileId.equals(profileId) & t.version.equals(version),
              ))
              .getSingleOrNull();
      if (row == null) return;
      final decodedPath = await _storedPaths.decode(row.sourcePath);
      await (delete(profiles)..where(
            (t) => t.profileId.equals(profileId) & t.version.equals(version),
          ))
          .go();
      await (delete(comparisonRows)..where(
            (t) =>
                t.profileId.equals(profileId) &
                t.profileVersion.equals(version),
          ))
          .go();
      final remaining = await select(profiles).get();
      var stillReferenced = false;
      final targetNorm = _normalizedPath(decodedPath);
      for (final other in remaining) {
        final otherPath = await _storedPaths.decode(other.sourcePath);
        if (_normalizedPath(otherPath) == targetNorm) {
          stillReferenced = true;
          break;
        }
      }
      if (!stillReferenced) {
        candidateToDelete = decodedPath;
      }
    });
    if (candidateToDelete == null) return;
    final support = await _resolveSupportDirectory();
    if (support == null) return;
    final profilesDir = _normalizedPath(p.join(support.path, 'profiles'));
    if (!p.posix.isWithin(profilesDir, _normalizedPath(candidateToDelete!))) {
      return;
    }
    try {
      final file = File(candidateToDelete!);
      if (await file.exists()) {
        await file.delete();
      }
    } on FileSystemException {
      // Best-effort cleanup of owned profile file.
    }
  }

  Future<void> removeProfile(String profileId, int version) =>
      (delete(profiles)..where(
            (t) => t.profileId.equals(profileId) & t.version.equals(version),
          ))
          .go();
}
