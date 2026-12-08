import 'dart:io';
import 'package:flutter/material.dart';

import '../../domain/entities/library_entities.dart';
import '../../domain/entities/song.dart';

class SongPropertiesHeader extends StatelessWidget {
  final Song song;
  final MetadataResult? meta;
  final bool hasArt;

  const SongPropertiesHeader({
    super.key,
    required this.song,
    required this.meta,
    required this.hasArt,
  });

  @override
  Widget build(BuildContext context) {
    final isVerified = song.metadataId != null;

    return Row(
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: hasArt
              ? Image.file(File(song.artworkPath!), width: 72, height: 72, fit: BoxFit.cover)
              : Container(
                  width: 72,
                  height: 72,
                  color: Theme.of(context).colorScheme.primaryContainer,
                  child: Icon(
                    Icons.music_note_rounded,
                    size: 32,
                    color: Theme.of(context).colorScheme.onPrimaryContainer,
                  ),
                ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                song.title ?? song.filename,
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 4),
              Text(
                song.artist ?? 'Unknown Artist',
                style: const TextStyle(fontSize: 13, color: Colors.white70),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: (isVerified ? Colors.green : Colors.orange).withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  isVerified
                      ? 'API Verified (${meta?.source ?? "online"})'
                      : 'Offline / Local Tags',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: isVerified ? Colors.greenAccent : Colors.orangeAccent,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class SongPropertyRow extends StatelessWidget {
  final String label;
  final String value;

  const SongPropertyRow({super.key, required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 90,
            child: Text(label, style: const TextStyle(fontSize: 12, color: Colors.white54)),
          ),
          Expanded(
            child: Text(value, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
          ),
        ],
      ),
    );
  }
}
