import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/metadata/song_metadata_processor.dart';
import '../../core/di/providers.dart';
import '../../domain/entities/library_entities.dart';
import '../../domain/entities/song.dart';
import 'song_properties_header.dart';

class SongPropertiesSheet extends ConsumerStatefulWidget {
  final Song song;

  const SongPropertiesSheet({super.key, required this.song});

  static Future<void> show(BuildContext context, Song song) {
    return showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF14161F),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => SongPropertiesSheet(song: song),
    );
  }

  @override
  ConsumerState<SongPropertiesSheet> createState() => _SongPropertiesSheetState();
}

class _SongPropertiesSheetState extends ConsumerState<SongPropertiesSheet> {
  late Song _song;
  MetadataResult? _meta;
  bool _fetching = false;

  @override
  void initState() {
    super.initState();
    _song = widget.song;
    _loadExtraMetadata();
  }

  Future<void> _loadExtraMetadata() async {
    final id = _song.metadataId;
    if (id == null) return;
    try {
      final repo = await ref.read(metadataRepositoryProvider.future);
      final meta = await repo.getById(id);
      if (mounted) setState(() => _meta = meta);
    } catch (e) {
      debugPrint('[song_properties_sheet] Failed loading metadata: $e');
    }
  }

  Future<void> _fetchFromApi() async {
    if (_fetching) return;
    setState(() => _fetching = true);
    try {
      final libraryRepo = await ref.read(libraryRepositoryProvider.future);
      final matcher = ref.read(songMatcherProvider);
      final artworkMgr = ref.read(artworkManagerProvider);
      final quality = ref.read(artworkQualityProvider);

      var targetSong = _song;
      if (targetSong.artworkPath != null && !File(targetSong.artworkPath!).existsSync()) {
        await libraryRepo.updateArtworkPath(targetSong.id, null);
        targetSong = (await libraryRepo.getSongById(targetSong.id)) ?? targetSong;
      }

      final res = await SongMetadataProcessor.processSong(
        song: targetSong,
        libraryRepo: libraryRepo,
        matcher: matcher,
        artworkMgr: artworkMgr,
        maxDimension: quality.maxDimension,
        jpegQuality: quality.jpegQuality,
      );

      final refreshed = await libraryRepo.getSongById(_song.id);
      if (refreshed != null && mounted) {
        setState(() => _song = refreshed);
        await _loadExtraMetadata();
        ref.invalidate(librarySongsProvider);
      }

      if (mounted) {
        final msg = res.outcome == SongFetchOutcome.apiMatch
            ? '✅ Updated metadata & cover from API'
            : res.outcome == SongFetchOutcome.apiError
                ? '⚠️ API error: ${res.apiError ?? "Check internet connection"}'
                : 'No online match found for this track';
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Fetch failed: $e')));
      }
    } finally {
      if (mounted) setState(() => _fetching = false);
    }
  }

  String _formatDuration(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  String _formatBytes(int? bytes) {
    if (bytes == null || bytes <= 0) return 'Unknown';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final hasArt = _song.artworkPath != null && File(_song.artworkPath!).existsSync();
    final hasLyrics = (_song.syncedLyrics?.trim().isNotEmpty ?? false) ||
        (_song.plainLyrics?.trim().isNotEmpty ?? false);
    final formatStr = [
      if (_song.codec != null) _song.codec!,
      if (_song.bitrate != null) '~${_song.bitrate} kbps',
    ].join(' • ');

    return SafeArea(
      child: DraggableScrollableSheet(
        initialChildSize: 0.72,
        minChildSize: 0.45,
        maxChildSize: 0.92,
        expand: false,
        builder: (ctx, controller) => ListView(
          controller: controller,
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 16),
            SongPropertiesHeader(song: _song, meta: _meta, hasArt: hasArt),
            const SizedBox(height: 16),
            FilledButton.tonalIcon(
              onPressed: _fetching ? null : _fetchFromApi,
              icon: _fetching
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.auto_fix_high_rounded, size: 18),
              label: Text(_fetching
                  ? 'Fetching Cover & Metadata…'
                  : hasArt
                      ? 'Re-fetch Metadata from API'
                      : 'Fetch Cover & Metadata from API'),
            ),
            const SizedBox(height: 16),
            const Divider(height: 1),
            const SizedBox(height: 8),
            SongPropertyRow(label: 'Album', value: _song.album ?? _meta?.album ?? 'Unknown Album'),
            SongPropertyRow(label: 'Artist', value: _song.artist ?? 'Unknown Artist'),
            if (_meta?.genre != null) SongPropertyRow(label: 'Genre', value: _meta!.genre!),
            if (_meta?.year != null) SongPropertyRow(label: 'Year', value: '${_meta!.year}'),
            if (_meta?.track != null) SongPropertyRow(label: 'Track #', value: '${_meta!.track}'),
            SongPropertyRow(label: 'Duration', value: _formatDuration(_song.duration)),
            SongPropertyRow(label: 'Format', value: formatStr.isEmpty ? 'Unknown' : formatStr),
            SongPropertyRow(label: 'File Size', value: _formatBytes(_song.sizeBytes)),
            SongPropertyRow(label: 'Cover Art', value: hasArt ? 'Cached locally' : 'Missing'),
            SongPropertyRow(label: 'Lyrics', value: hasLyrics ? 'Cached offline' : 'Loaded on demand'),
            SongPropertyRow(label: 'File Path', value: _song.path),
          ],
        ),
      ),
    );
  }
}
