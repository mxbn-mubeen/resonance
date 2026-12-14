import 'dart:io';
import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:flutter/foundation.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:path_provider/path_provider.dart';

import '../../data/repositories/library_repository.dart';

/// Watches the folders the user opted into (Folder Manager) and performs
/// incremental scans: only touches files whose modified-timestamp changed
/// since the last scan (see design doc's "Performance" section - never
/// rescan everything).
class ScannerService {
  final OnAudioQuery _audioQuery;
  final LibraryRepository libraryRepository;

  ScannerService({required this.libraryRepository, OnAudioQuery? audioQuery})
      : _audioQuery = audioQuery ?? OnAudioQuery();

  /// Returns true if permission was granted.
  Future<bool> requestPermission() => _audioQuery.permissionsRequest();

  /// Full incremental scan pass:
  /// 1. Query MediaStore for all audio files.
  /// 2. Filter to only user-included folders (excludes Telegram/WhatsApp/etc).
  /// 3. Diff against DB by (path, modified) to find new/changed files -
  ///    unchanged files are skipped entirely, not re-written.
  /// 4. Diff DB paths against MediaStore results to find deleted files.
  Future<ScanResult> scan({required List<String> includedFolderPaths}) async {
    final songs = await _audioQuery.querySongs(
      sortType: SongSortType.DATE_ADDED,
      orderType: OrderType.DESC_OR_GREATER,
      uriType: UriType.EXTERNAL,
    );

    final relevant = songs.where((s) {
      final path = s.data;
      if (includedFolderPaths.isEmpty) return true;
      return includedFolderPaths.any((folder) => path.startsWith(folder));
    }).toList();

    // Fetch the existing library once (not per-song) and index by path, so
    // each scanned file is an O(1) lookup instead of a query.
    final existingByPath = {
      for (final s in await libraryRepository.getAllSongs(includeHidden: true)) s.path: s,
    };

    int newCount = 0;
    int updatedCount = 0;
    int unchangedCount = 0;

    final docsDir = await getApplicationDocumentsDirectory();
    final artDir = Directory('${docsDir.path}/artworks');

    for (final song in relevant) {
      final modified = DateTime.fromMillisecondsSinceEpoch((song.dateModified ?? 0) * 1000);
      final existing = existingByPath[song.data];
      final fileChanged = existing == null ||
          existing.modified != modified ||
          existing.sizeBytes != song.size;
      final missingArtwork = existing?.artworkPath == null ||
          !File(existing!.artworkPath!).existsSync();
      final missingTechProps = existing?.codec == null || existing?.bitrate == null;

      if (existing == null) {
        newCount++;
      } else if (fileChanged || missingArtwork || missingTechProps) {
        // Modified timestamp is the primary signal; size catches edge cases where
        // mtime matched despite file replacement. Missing/broken artwork or
        // unpopulated codec/bitrate also triggers a metadata/artwork refresh.
        updatedCount++;
      } else {
        unchangedCount++;
        continue; // skip the write entirely - this is the actual fix
      }

      String? localArtworkPath = missingArtwork ? null : existing?.artworkPath;
      if (localArtworkPath == null) {
        Uint8List? artworkBytes;
        try {
          artworkBytes = await _audioQuery.queryArtwork(song.id, ArtworkType.AUDIO, size: 400);
        } catch (e) {
          debugPrint('[scanner_service] MediaStore artwork query failed: $e');
        }

        // Fallback to reading embedded APIC frame directly when MediaStore misses it.
        if (artworkBytes == null || artworkBytes.isEmpty) {
          try {
            final meta = readMetadata(File(song.data), getImage: true);
            if (meta.pictures.isNotEmpty) {
              artworkBytes = meta.pictures.first.bytes;
            }
          } catch (e) {
            debugPrint('[scanner_service] Embedded picture read failed: $e');
          }
        }

        if (artworkBytes != null && artworkBytes.isNotEmpty) {
          try {
            if (!await artDir.exists()) await artDir.create(recursive: true);
            final file = File('${artDir.path}/${song.id}.jpg');
            await file.writeAsBytes(artworkBytes);
            localArtworkPath = file.path;
          } catch (e) {
            debugPrint('[scanner_service] Artwork cache write failed: $e');
          }
        } else if (existing?.artworkPath != null) {
          // Existing artwork path on disk vanished and could not be re-extracted.
          await libraryRepository.updateArtworkPath(existing!.id, null);
        }
      }

      final durationMs = song.duration ?? 0;
      final rawArtist = song.artist?.trim();
      final hasValidArtist = rawArtist != null &&
          rawArtist.isNotEmpty &&
          rawArtist != '<unknown>' &&
          rawArtist.toLowerCase() != 'unknown artist';
      final rawTitle = song.title?.trim();
      final parsed = _parseTitleAndArtistFromFilename(song.displayNameWOExt);

      final resolvedArtist = hasValidArtist ? rawArtist : parsed.$1;
      final shouldUseParsedTitle = parsed.$2 != null &&
          (rawTitle == null ||
              rawTitle.isEmpty ||
              rawTitle == '<unknown>' ||
              rawTitle == song.displayNameWOExt.trim());
      final resolvedTitle = shouldUseParsedTitle
          ? parsed.$2
          : (rawTitle != null && rawTitle.isNotEmpty && rawTitle != '<unknown>')
              ? rawTitle
              : song.displayNameWOExt;

      final rawAlbum = song.album?.trim();
      final resolvedAlbum =
          (rawAlbum != null && rawAlbum.isNotEmpty && rawAlbum != '<unknown>')
              ? rawAlbum
              : null;

      await libraryRepository.upsertScannedSong(
        path: song.data,
        filename: song.displayNameWOExt,
        duration: Duration(milliseconds: durationMs),
        modified: modified,
        title: resolvedTitle,
        artist: resolvedArtist,
        album: resolvedAlbum,
        bitrate: _estimateBitrateKbps(song.size, durationMs),
        codec: _extractCodec(song.data),
        sizeBytes: song.size,
        artworkPath: localArtworkPath,
      );
    }

    final currentPaths = relevant.map((s) => s.data).toSet();
    final deletedPaths = existingByPath.keys.toSet().difference(currentPaths).toList();
    if (deletedPaths.isNotEmpty) {
      await libraryRepository.removeByPaths(deletedPaths);
    }

    return ScanResult(
      newOrUpdated: newCount,
      updated: updatedCount,
      unchanged: unchangedCount,
      deleted: deletedPaths.length,
    );
  }

  static String? _extractCodec(String path) {
    final dot = path.lastIndexOf('.');
    if (dot == -1 || dot == path.length - 1) return null;
    final ext = path.substring(dot + 1).trim().toUpperCase();
    return ext.isEmpty ? null : ext;
  }

  static int? _estimateBitrateKbps(int sizeBytes, int durationMs) {
    if (sizeBytes <= 0 || durationMs <= 0) return null;
    return ((sizeBytes * 8) / (durationMs / 1000.0) / 1000.0).round();
  }

  /// Splits `"Artist - Title"` filenames offline when ID3 tags are missing.
  static (String?, String?) _parseTitleAndArtistFromFilename(String filename) {
    final sepIndex = filename.indexOf(' - ');
    if (sepIndex <= 0) return (null, null);
    final artist = filename.substring(0, sepIndex).trim();
    final title = filename.substring(sepIndex + 3).trim();
    if (artist.isEmpty || title.isEmpty) return (null, null);
    return (artist, title);
  }
}

class ScanResult {
  final int newOrUpdated;
  final int updated;
  final int unchanged;
  final int deleted;

  ScanResult({
    required this.newOrUpdated,
    required this.updated,
    this.unchanged = 0,
    required this.deleted,
  });
}
