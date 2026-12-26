import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../domain/models/media_metadata.dart';

const int _maxTagBlockBytes = 16 * 1024 * 1024;
const int _maxTagFrameBytes = 8 * 1024 * 1024;
const int _maxArtworkBytes = 12 * 1024 * 1024;

/// Represents a media track discovered during stream inspection.
class DiscoveredTrack {
  const DiscoveredTrack({
    required this.id,
    required this.isVideo,
    this.isAudio = false,
    this.isArtwork = false,
    this.codec,
    this.sampleRate,
    this.channels,
    this.bitrate,
    this.bitsPerSample,
    this.width,
    this.height,
    this.fps,
  });

  final String id;
  final bool isVideo;
  final bool isAudio;
  final bool isArtwork;
  final String? codec;
  final int? sampleRate;
  final int? channels;
  final int? bitrate;
  final int? bitsPerSample;
  final int? width;
  final int? height;
  final double? fps;
}

/// Information discovered during media stream and tag inspection.
class DiscoveredMediaInfo {
  const DiscoveredMediaInfo({
    required this.tracks,
    required this.rawTags,
    this.duration = Duration.zero,
    this.hasEmbeddedArtwork = false,
    this.embeddedArtworkBytes,
    this.audioInfo,
    this.videoInfo,
  });

  final List<DiscoveredTrack> tracks;
  final Map<String, String> rawTags;
  final Duration duration;
  final bool hasEmbeddedArtwork;
  final Uint8List? embeddedArtworkBytes;
  final AudioTechnicalInfo? audioInfo;
  final VideoTechnicalInfo? videoInfo;
}

class PureDartMediaParser {
  const PureDartMediaParser();

  /// Attempts to parse tags and artwork from known audio/video file containers.
  Future<DiscoveredMediaInfo?> parse(String filePath) async {
    final file = File(filePath);

    RandomAccessFile? raf;
    try {
      raf = await file.open(mode: FileMode.read);
      final length = await raf.length();
      if (length < 16) return null;

      final header = await raf.read(16);
      if (header.length < 16) return null;

      // Check ID3v2
      if (header[0] == 0x49 && header[1] == 0x44 && header[2] == 0x33) {
        return await _parseId3v2(raf, length, header);
      }

      // Check raw MPEG audio (MP3/MP2 without ID3v2 prefix)
      if (header[0] == 0xFF && (header[1] & 0xE0) == 0xE0) {
        return await _parseRawMpegAudio(raf, length, header);
      }

      // Check FLAC ('fLaC')
      if (header[0] == 0x66 &&
          header[1] == 0x4C &&
          header[2] == 0x61 &&
          header[3] == 0x43) {
        return await _parseFlac(raf, length);
      }

      if (header[0] == 0x4f &&
          header[1] == 0x67 &&
          header[2] == 0x67 &&
          header[3] == 0x53) {
        await raf.setPosition(0);
        return await _parseOgg(raf, length);
      }

      // Check EBML / Matroska / WebM (0x1A 0x45 0xDF 0xA3)
      if (header[0] == 0x1A &&
          header[1] == 0x45 &&
          header[2] == 0xDF &&
          header[3] == 0xA3) {
        await raf.setPosition(0);
        return await _parseMatroska(raf, length);
      }

      // Check MP4 / M4A / MOV (ftyp atom or moov atom)
      final boxType = String.fromCharCodes(header, 4, 8);
      if (boxType == 'ftyp' || boxType == 'moov') {
        await raf.setPosition(0);
        return await _parseMp4(raf, length);
      }

      return null;
    } catch (_) {
      return null;
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
    }
  }

  Future<DiscoveredMediaInfo?> _parseId3v2(
    RandomAccessFile raf,
    int fileLength,
    Uint8List initialHeader,
  ) async {
    final majorVersion = initialHeader[3];
    final flags = initialHeader[5];
    final tagSize = _readSyncSafeIntAt(initialHeader, 6);
    final rawTagEnd = 10 + tagSize;
    final clampedTagSize = tagSize
        .clamp(0, (fileLength - 10).clamp(0, _maxTagBlockBytes))
        .toInt();

    final rawTags = <String, String>{};
    Uint8List? artworkBytes;
    bool hasArtwork = false;

    // Read the entire ID3v2 tag block in one buffered read instead of dozens
    // of tiny per-frame `position()` / `read()` syscalls.
    if (clampedTagSize > 0) {
      await raf.setPosition(10);
      final tagBytes = await raf.read(clampedTagSize);
      var pos = 0;

      // Skip optional extended header (bit 6 in flags)
      if ((flags & 0x40) != 0 && pos + 4 <= tagBytes.length) {
        final extSize = majorVersion == 4
            ? _readSyncSafeIntAt(tagBytes, pos)
            : _readBigEndianInt32At(tagBytes, pos);
        if (majorVersion == 4) {
          pos += extSize;
        } else {
          pos += 4 + extSize;
        }
      }

      final frameHeaderLength = majorVersion >= 3 ? 10 : 6;
      while (pos + frameHeaderLength <= tagBytes.length) {
        if (tagBytes[pos] == 0) break; // Padding reached

        String frameId;
        int frameSize;
        if (majorVersion >= 3) {
          frameId = String.fromCharCodes(tagBytes, pos, pos + 4);
          frameSize = majorVersion == 4
              ? _readSyncSafeIntAt(tagBytes, pos + 4)
              : _readBigEndianInt32At(tagBytes, pos + 4);
        } else {
          frameId = String.fromCharCodes(tagBytes, pos, pos + 3);
          frameSize =
              (tagBytes[pos + 3] << 16) |
              (tagBytes[pos + 4] << 8) |
              tagBytes[pos + 5];
        }
        pos += frameHeaderLength;

        if (frameSize <= 0 || pos + frameSize > tagBytes.length) {
          break;
        }
        if (frameSize > _maxTagFrameBytes) {
          pos += frameSize;
          continue;
        }

        final frameData = Uint8List.sublistView(tagBytes, pos, pos + frameSize);
        pos += frameSize;

        if (frameId.startsWith('T') && frameId != 'TXXX') {
          final text = _decodeId3Text(frameData);
          if (text != null && text.isNotEmpty) {
            rawTags[frameId] = text;
          }
        } else if (frameId == 'APIC' || frameId == 'PIC') {
          hasArtwork = true;
          artworkBytes = _extractId3ApicBytes(
            frameData,
            version22: frameId == 'PIC',
          );
        }
      }
    }

    // Parse the first MPEG audio frame (plus Xing/Info/VBRI header) right
    // after the ID3v2 tag so MP3s hit the pure-Dart fast path instead of
    // falling back to single-threaded native libmpv.
    final mpeg = rawTagEnd < fileLength
        ? await _parseMpegAudioAt(raf, rawTagEnd, fileLength)
        : null;

    final tracks = <DiscoveredTrack>[
      DiscoveredTrack(
        id: '1',
        isVideo: false,
        isAudio: true,
        codec: mpeg?.audioInfo.codec,
        sampleRate: mpeg?.audioInfo.sampleRate,
        channels: mpeg?.audioInfo.channels,
      ),
      if (hasArtwork)
        const DiscoveredTrack(
          id: 'artwork',
          isVideo: true,
          isAudio: false,
          isArtwork: true,
        ),
    ];

    return DiscoveredMediaInfo(
      tracks: tracks,
      rawTags: rawTags,
      duration: mpeg?.duration ?? Duration.zero,
      hasEmbeddedArtwork: hasArtwork,
      embeddedArtworkBytes: artworkBytes,
      audioInfo: mpeg?.audioInfo,
    );
  }

  Future<DiscoveredMediaInfo?> _parseRawMpegAudio(
    RandomAccessFile raf,
    int fileLength,
    Uint8List initialHeader,
  ) async {
    final mpeg = await _parseMpegAudioAt(raf, 0, fileLength);
    if (mpeg == null) return null;
    return DiscoveredMediaInfo(
      tracks: <DiscoveredTrack>[
        DiscoveredTrack(
          id: '1',
          isVideo: false,
          isAudio: true,
          codec: mpeg.audioInfo.codec,
          sampleRate: mpeg.audioInfo.sampleRate,
          channels: mpeg.audioInfo.channels,
        ),
      ],
      rawTags: const <String, String>{},
      duration: mpeg.duration,
      audioInfo: mpeg.audioInfo,
    );
  }

  static const List<int> _mpeg1L1Bitrates = [
    0,
    32,
    64,
    96,
    128,
    160,
    192,
    224,
    256,
    288,
    320,
    352,
    384,
    416,
    448,
    0,
  ];
  static const List<int> _mpeg1L2Bitrates = [
    0,
    32,
    48,
    56,
    64,
    80,
    96,
    112,
    128,
    160,
    192,
    224,
    256,
    320,
    384,
    0,
  ];
  static const List<int> _mpeg1L3Bitrates = [
    0,
    32,
    40,
    48,
    56,
    64,
    80,
    96,
    112,
    128,
    160,
    192,
    224,
    256,
    320,
    0,
  ];
  static const List<int> _mpeg2L1Bitrates = [
    0,
    32,
    48,
    56,
    64,
    80,
    96,
    112,
    128,
    144,
    160,
    176,
    192,
    224,
    256,
    0,
  ];
  static const List<int> _mpeg2L23Bitrates = [
    0,
    8,
    16,
    24,
    32,
    40,
    48,
    56,
    64,
    80,
    96,
    112,
    128,
    144,
    160,
    0,
  ];
  static const List<int> _mpeg1SampleRates = [44100, 48000, 32000, 0];
  static const List<int> _mpeg2SampleRates = [22050, 24000, 16000, 0];
  static const List<int> _mpeg25SampleRates = [11025, 12000, 8000, 0];

  Future<({Duration duration, AudioTechnicalInfo audioInfo})?>
  _parseMpegAudioAt(
    RandomAccessFile raf,
    int audioOffset,
    int fileLength,
  ) async {
    final scanLen = (fileLength - audioOffset).clamp(0, 8192).toInt();
    if (scanLen < 4) return null;
    await raf.setPosition(audioOffset);
    final buf = await raf.read(scanLen);
    if (buf.length < 4) return null;

    for (var i = 0; i + 4 <= buf.length; i++) {
      if (buf[i] != 0xFF || (buf[i + 1] & 0xE0) != 0xE0) continue;

      final versionBits = (buf[i + 1] >> 3) & 0x03; // 0=2.5, 1=res, 2=2, 3=1
      final layerBits = (buf[i + 1] >> 1) & 0x03; // 0=res, 1=L3, 2=L2, 3=L1
      final bitrateIdx = (buf[i + 2] >> 4) & 0x0F;
      final sampleRateIdx = (buf[i + 2] >> 2) & 0x03;
      final channelMode = (buf[i + 3] >> 6) & 0x03;

      if (versionBits == 1 ||
          layerBits == 0 ||
          bitrateIdx == 0 ||
          bitrateIdx == 15 ||
          sampleRateIdx == 3) {
        continue;
      }

      final isMpeg1 = versionBits == 3;
      final sampleRate = switch (versionBits) {
        3 => _mpeg1SampleRates[sampleRateIdx],
        2 => _mpeg2SampleRates[sampleRateIdx],
        _ => _mpeg25SampleRates[sampleRateIdx],
      };
      final bitrateKbps = switch ((isMpeg1, layerBits)) {
        (true, 3) => _mpeg1L1Bitrates[bitrateIdx],
        (true, 2) => _mpeg1L2Bitrates[bitrateIdx],
        (true, 1) => _mpeg1L3Bitrates[bitrateIdx],
        (false, 3) => _mpeg2L1Bitrates[bitrateIdx],
        _ => _mpeg2L23Bitrates[bitrateIdx],
      };
      if (sampleRate <= 0 || bitrateKbps <= 0) continue;

      final channels = channelMode == 3 ? 1 : 2;
      final samplesPerFrame = switch (layerBits) {
        3 => 384,
        2 => 1152,
        _ => isMpeg1 ? 1152 : 576,
      };
      final codec = switch (layerBits) {
        3 => 'mp1',
        2 => 'mp2',
        _ => 'mp3',
      };

      // Check for Xing / Info VBR header inside Layer III first frame.
      int? totalFrames;
      int? vbrBytes;
      if (layerBits == 1) {
        final sideInfoSize = isMpeg1
            ? (channels == 1 ? 17 : 32)
            : (channels == 1 ? 9 : 17);
        final xingPos = i + 4 + sideInfoSize;
        if (xingPos + 12 <= buf.length) {
          final isXing =
              buf[xingPos] == 0x58 &&
              buf[xingPos + 1] == 0x69 &&
              buf[xingPos + 2] == 0x6E &&
              buf[xingPos + 3] == 0x67; // 'Xing'
          final isInfo =
              buf[xingPos] == 0x49 &&
              buf[xingPos + 1] == 0x6E &&
              buf[xingPos + 2] == 0x66 &&
              buf[xingPos + 3] == 0x6F; // 'Info'
          if (isXing || isInfo) {
            final xingFlags = _readBigEndianInt32At(buf, xingPos + 4);
            var cursor = xingPos + 8;
            if ((xingFlags & 0x01) != 0 && cursor + 4 <= buf.length) {
              totalFrames = _readBigEndianInt32At(buf, cursor);
              cursor += 4;
            }
            if ((xingFlags & 0x02) != 0 && cursor + 4 <= buf.length) {
              vbrBytes = _readBigEndianInt32At(buf, cursor);
            }
          }
        }
        // Check Fraunhofer VBRI header at fixed frame + 36 offset.
        if (totalFrames == null) {
          final vbriPos = i + 36;
          if (vbriPos + 18 <= buf.length &&
              buf[vbriPos] == 0x56 &&
              buf[vbriPos + 1] == 0x42 &&
              buf[vbriPos + 2] == 0x52 &&
              buf[vbriPos + 3] == 0x49) {
            vbrBytes = _readBigEndianInt32At(buf, vbriPos + 10);
            totalFrames = _readBigEndianInt32At(buf, vbriPos + 14);
          }
        }
      }

      Duration duration = Duration.zero;
      var bitrate = bitrateKbps * 1000;
      if (totalFrames != null && totalFrames > 0) {
        final micros = (totalFrames * samplesPerFrame * 1000000 / sampleRate)
            .round();
        duration = Duration(microseconds: micros);
        if (micros > 0) {
          final byteCount = (vbrBytes != null && vbrBytes > 0)
              ? vbrBytes
              : (fileLength - (audioOffset + i));
          if (byteCount > 0) {
            bitrate = (byteCount * 8 * 1000000 / micros).round();
          }
        }
      } else {
        // CBR duration estimate from audio payload bytes.
        final audioBytes = fileLength - (audioOffset + i);
        if (audioBytes > 0 && bitrate > 0) {
          final micros = (audioBytes * 8 * 1000000 / bitrate).round();
          duration = Duration(microseconds: micros);
        }
      }

      if (duration <= Duration.zero) continue;

      return (
        duration: duration,
        audioInfo: AudioTechnicalInfo(
          codec: codec,
          sampleRate: sampleRate,
          channels: channels,
          bitrate: bitrate,
        ),
      );
    }

    return null;
  }

  Future<DiscoveredMediaInfo?> _parseFlac(
    RandomAccessFile raf,
    int fileLength,
  ) async {
    var pos = 4;
    await raf.setPosition(pos); // Skip 'fLaC'
    final rawTags = <String, String>{};
    Uint8List? artworkBytes;
    bool hasArtwork = false;
    Duration duration = Duration.zero;
    AudioTechnicalInfo? audioInfo;

    bool isLast = false;
    while (!isLast && pos + 4 <= fileLength) {
      final header = await raf.read(4);
      if (header.length < 4) break;
      pos += 4;

      isLast = (header[0] & 0x80) != 0;
      final blockType = header[0] & 0x7F;
      final blockLength = (header[1] << 16) | (header[2] << 8) | header[3];

      if (blockLength < 0 || pos + blockLength > fileLength) {
        break;
      }
      final maxBlock = blockType == 6 ? _maxArtworkBytes : _maxTagBlockBytes;
      if (blockLength > maxBlock) {
        pos += blockLength;
        await raf.setPosition(pos);
        continue;
      }

      final blockData = await raf.read(blockLength);
      if (blockData.length < blockLength) break;
      pos += blockLength;

      if (blockType == 0 && blockData.length >= 18) {
        // STREAMINFO
        final srPart1 = blockData[10];
        final srPart2 = blockData[11];
        final srPart3 = blockData[12];
        final sampleRate = (srPart1 << 12) | (srPart2 << 4) | (srPart3 >> 4);
        final channels = ((srPart3 >> 1) & 0x07) + 1;
        final bpsPart2 = blockData[13];
        final bitsPerSample = (((srPart3 & 0x01) << 4) | (bpsPart2 >> 4)) + 1;

        final totalSamples =
            ((bpsPart2 & 0x0F) * 0x100000000) +
            (blockData[14] << 24) +
            (blockData[15] << 16) +
            (blockData[16] << 8) +
            blockData[17];

        if (sampleRate > 0) {
          final microseconds = (totalSamples * 1000000 / sampleRate).round();
          duration = Duration(microseconds: microseconds);
        }

        audioInfo = AudioTechnicalInfo(
          codec: 'flac',
          sampleRate: sampleRate > 0 ? sampleRate : null,
          channels: channels,
          bitsPerSample: bitsPerSample,
        );
      } else if (blockType == 4) {
        // VORBIS_COMMENT
        _parseVorbisComment(blockData, rawTags);
      } else if (blockType == 6) {
        // PICTURE
        hasArtwork = true;
        artworkBytes = _extractFlacPicture(blockData);
      }
    }

    final tracks = <DiscoveredTrack>[
      DiscoveredTrack(
        id: '1',
        isVideo: false,
        isAudio: true,
        codec: audioInfo?.codec ?? 'flac',
        sampleRate: audioInfo?.sampleRate,
        channels: audioInfo?.channels,
      ),
      if (hasArtwork)
        const DiscoveredTrack(
          id: 'artwork',
          isVideo: true,
          isAudio: false,
          isArtwork: true,
        ),
    ];

    return DiscoveredMediaInfo(
      tracks: tracks,
      rawTags: rawTags,
      duration: duration,
      hasEmbeddedArtwork: hasArtwork,
      embeddedArtworkBytes: artworkBytes,
      audioInfo: audioInfo,
    );
  }

  Future<DiscoveredMediaInfo?> _parseMp4(
    RandomAccessFile raf,
    int fileLength,
  ) async {
    final rawTags = <String, String>{};
    Uint8List? artworkBytes;
    bool hasArtwork = false;
    Duration duration = Duration.zero;

    // Scan top-level atoms looking for 'moov'
    var pos = 0;
    while (pos + 8 <= fileLength) {
      final atomStart = pos;
      final header = await raf.read(8);
      if (header.length < 8) break;
      var size = _readBigEndianInt32At(header, 0);
      final type = String.fromCharCodes(header, 4, 8);
      var headerSize = 8;
      if (size == 1) {
        final extended = await raf.read(8);
        if (extended.length < 8) break;
        final high = _readBigEndianInt32At(extended, 0);
        final low = _readBigEndianInt32At(extended, 4);
        if (high > 0x7fffffff) break;
        size = (high << 32) | low;
        headerSize = 16;
      } else if (size == 0) {
        size = fileLength - atomStart;
      }
      if (size < headerSize || atomStart + size > fileLength) break;
      final atomDataSize = size - headerSize;
      pos = atomStart + headerSize;

      if (type == 'moov' && atomDataSize > 0) {
        final availableBytes = fileLength - pos;
        if (atomDataSize > _maxTagBlockBytes || atomDataSize > availableBytes) {
          break;
        }
        final moovBytes = await raf.read(atomDataSize);
        _searchMp4Ilst(moovBytes, rawTags, (art) {
          hasArtwork = true;
          artworkBytes = art;
        });
        return _parseMp4MoovDetails(
          moovBytes,
          rawTags: rawTags,
          hasArtwork: hasArtwork,
          artworkBytes: artworkBytes,
        );
      } else {
        pos = atomStart + size;
        await raf.setPosition(pos);
      }
    }

    return DiscoveredMediaInfo(
      tracks: const [],
      rawTags: rawTags,
      duration: duration,
      hasEmbeddedArtwork: hasArtwork,
      embeddedArtworkBytes: artworkBytes,
    );
  }

  static void _walkMp4Boxes(
    Uint8List bytes,
    int start,
    int end,
    void Function(String type, int dataStart, int dataEnd) onBox,
  ) {
    var pos = start;
    while (pos + 8 <= end) {
      final rawSize = _readUint32BE(bytes, pos);
      final type = String.fromCharCodes(bytes, pos + 4, pos + 8);
      var hdr = 8;
      int size = rawSize;
      if (rawSize == 1) {
        if (pos + 16 > end) break;
        final hi = _readUint32BE(bytes, pos + 8);
        final lo = _readUint32BE(bytes, pos + 12);
        if (hi > 0x7fffffff) break;
        size = (hi << 32) | lo;
        hdr = 16;
      } else if (rawSize == 0) {
        size = end - pos;
      }
      if (size < hdr || pos + size > end) break;
      onBox(type, pos + hdr, pos + size);
      pos += size;
    }
  }

  static int _readUint16BE(Uint8List b, int o) => (b[o] << 8) | b[o + 1];

  static int _readUint32BE(Uint8List b, int o) =>
      ((b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]) &
      0xFFFFFFFF;

  static int _readUint64BE(Uint8List b, int o) =>
      (_readUint32BE(b, o) << 32) | _readUint32BE(b, o + 4);

  static String _normalizeMp4Codec(String fourCc, {required bool isVideo}) {
    final lower = fourCc.trim().toLowerCase();
    if (isVideo) {
      switch (lower) {
        case 'avc1':
        case 'avc2':
        case 'avc3':
        case 'avc4':
          return 'h264';
        case 'hvc1':
        case 'hev1':
          return 'hevc';
        case 'vp08':
          return 'vp8';
        case 'vp09':
          return 'vp9';
        case 'av01':
          return 'av1';
        case 'mp4v':
          return 'mpeg4';
        default:
          return lower;
      }
    }
    switch (lower) {
      case 'mp4a':
        return 'aac';
      case 'ac-3':
        return 'ac3';
      case 'ec-3':
        return 'eac3';
      case 'opus':
        return 'opus';
      case 'alac':
        return 'alac';
      case 'flac':
        return 'flac';
      case 'mlpa':
        return 'truehd';
      default:
        return lower;
    }
  }

  static int? _readMp4BtrtAvgBitrate(
    Uint8List bytes,
    int subStart,
    int subEnd,
  ) {
    int? bitrate;
    _walkMp4Boxes(bytes, subStart, subEnd, (type, s, e) {
      if (type == 'btrt' && e - s >= 12) {
        final avg = _readUint32BE(bytes, s + 8);
        if (avg > 0) bitrate = avg;
      } else if (type == 'wave' || type == 'sinf') {
        bitrate ??= _readMp4BtrtAvgBitrate(bytes, s, e);
      }
    });
    return bitrate;
  }

  DiscoveredMediaInfo _parseMp4MoovDetails(
    Uint8List moov, {
    required Map<String, String> rawTags,
    required bool hasArtwork,
    required Uint8List? artworkBytes,
  }) {
    var movieDuration = Duration.zero;
    final tracks = <DiscoveredTrack>[];
    VideoTechnicalInfo? videoInfo;
    AudioTechnicalInfo? audioInfo;

    _walkMp4Boxes(moov, 0, moov.length, (type, start, end) {
      if (type == 'mvhd' && end - start >= 20) {
        final version = moov[start];
        int timescale = 0;
        int durUnits = 0;
        if (version == 0 && end - start >= 20) {
          timescale = _readUint32BE(moov, start + 12);
          durUnits = _readUint32BE(moov, start + 16);
        } else if (version == 1 && end - start >= 32) {
          timescale = _readUint32BE(moov, start + 20);
          durUnits = _readUint64BE(moov, start + 24);
        }
        if (timescale > 0 && durUnits > 0) {
          movieDuration = Duration(
            milliseconds: ((durUnits * 1000) / timescale).round(),
          );
        }
      } else if (type == 'trak') {
        int? tkhdWidth;
        int? tkhdHeight;
        int mdTimescale = 0;
        int mdDurUnits = 0;
        String? handlerType;
        String? codec;
        int? width;
        int? height;
        int? sampleRate;
        int? channels;
        int? bitrate;
        int totalSamples = 0;

        _walkMp4Boxes(moov, start, end, (tBox, ts, te) {
          if (tBox == 'tkhd' && te - ts >= 84) {
            final version = moov[ts];
            final wOff = version == 1 ? ts + 88 : ts + 76;
            final hOff = version == 1 ? ts + 92 : ts + 80;
            if (hOff + 4 <= te) {
              final w = _readUint32BE(moov, wOff) >> 16;
              final h = _readUint32BE(moov, hOff) >> 16;
              if (w > 0 && h > 0) {
                tkhdWidth = w;
                tkhdHeight = h;
              }
            }
          } else if (tBox == 'mdia') {
            _walkMp4Boxes(moov, ts, te, (mBox, ms, me) {
              if (mBox == 'mdhd' && me - ms >= 20) {
                final version = moov[ms];
                if (version == 0 && me - ms >= 20) {
                  mdTimescale = _readUint32BE(moov, ms + 12);
                  mdDurUnits = _readUint32BE(moov, ms + 16);
                } else if (version == 1 && me - ms >= 32) {
                  mdTimescale = _readUint32BE(moov, ms + 20);
                  mdDurUnits = _readUint64BE(moov, ms + 24);
                }
              } else if (mBox == 'hdlr' && me - ms >= 12) {
                handlerType = String.fromCharCodes(moov, ms + 8, ms + 12);
              } else if (mBox == 'minf') {
                _walkMp4Boxes(moov, ms, me, (nBox, ns, ne) {
                  if (nBox != 'stbl') return;
                  _walkMp4Boxes(moov, ns, ne, (sBox, ss, se) {
                    if (sBox == 'stsd' && se - ss >= 16) {
                      final entryCount = _readUint32BE(moov, ss + 4);
                      if (entryCount <= 0) return;
                      final entryStart = ss + 8;
                      if (entryStart + 8 > se) return;
                      final entrySize = _readUint32BE(moov, entryStart);
                      final entryEnd = (entryStart + entrySize).clamp(
                        entryStart,
                        se,
                      );
                      final fourCc = String.fromCharCodes(
                        moov,
                        entryStart + 4,
                        entryStart + 8,
                      );
                      if (handlerType == 'vide') {
                        codec = _normalizeMp4Codec(fourCc, isVideo: true);
                        if (entryStart + 36 <= entryEnd) {
                          final w = _readUint16BE(moov, entryStart + 32);
                          final h = _readUint16BE(moov, entryStart + 34);
                          if (w > 0 && h > 0) {
                            width = w;
                            height = h;
                          }
                        }
                        if (entryStart + 86 < entryEnd) {
                          bitrate ??= _readMp4BtrtAvgBitrate(
                            moov,
                            entryStart + 86,
                            entryEnd,
                          );
                        }
                      } else if (handlerType == 'soun') {
                        codec = _normalizeMp4Codec(fourCc, isVideo: false);
                        if (entryStart + 36 <= entryEnd) {
                          final ch = _readUint16BE(moov, entryStart + 24);
                          final sr = _readUint32BE(moov, entryStart + 32) >> 16;
                          if (ch > 0) channels = ch;
                          if (sr > 0) sampleRate = sr;
                        }
                        if (entryStart + 36 < entryEnd) {
                          bitrate ??= _readMp4BtrtAvgBitrate(
                            moov,
                            entryStart + 36,
                            entryEnd,
                          );
                        }
                      }
                    } else if (sBox == 'stts' && se - ss >= 8) {
                      final entryCount = _readUint32BE(
                        moov,
                        ss + 4,
                      ).clamp(0, 4096);
                      var pOff = ss + 8;
                      var sum = 0;
                      for (var i = 0; i < entryCount && pOff + 8 <= se; i++) {
                        sum += _readUint32BE(moov, pOff);
                        pOff += 8;
                      }
                      totalSamples = sum;
                    }
                  });
                });
              }
            });
          }
        });

        if (handlerType == 'vide') {
          width ??= tkhdWidth;
          height ??= tkhdHeight;
          double? fps;
          if (totalSamples > 0 && mdTimescale > 0 && mdDurUnits > 0) {
            final computed = (totalSamples * mdTimescale) / mdDurUnits;
            if (computed >= 0.5 && computed <= 240.0) {
              fps = double.parse(computed.toStringAsFixed(3));
            }
          }
          tracks.add(
            DiscoveredTrack(
              id: 'video-${tracks.length}',
              isVideo: true,
              codec: codec,
              width: width,
              height: height,
              fps: fps,
              bitrate: bitrate,
            ),
          );
          videoInfo ??= VideoTechnicalInfo(
            codec: codec,
            width: width,
            height: height,
            fps: fps,
            bitrate: bitrate,
          );
        } else if (handlerType == 'soun') {
          tracks.add(
            DiscoveredTrack(
              id: 'audio-${tracks.length}',
              isVideo: false,
              isAudio: true,
              codec: codec,
              sampleRate: sampleRate,
              channels: channels,
              bitrate: bitrate,
            ),
          );
          audioInfo ??= AudioTechnicalInfo(
            codec: codec,
            sampleRate: sampleRate,
            channels: channels,
            bitrate: bitrate,
          );
        }
      }
    });

    return DiscoveredMediaInfo(
      tracks: tracks,
      rawTags: rawTags,
      duration: movieDuration,
      hasEmbeddedArtwork: hasArtwork,
      embeddedArtworkBytes: artworkBytes,
      audioInfo: audioInfo,
      videoInfo: (videoInfo != null && !videoInfo!.isEmpty) ? videoInfo : null,
    );
  }

  Future<DiscoveredMediaInfo?> _parseMatroska(
    RandomAccessFile raf,
    int fileLength,
  ) async {
    Future<(int id, int size, int dataOffset)?> readElementHeaderAt(
      int pos,
    ) async {
      if (pos >= fileLength) return null;
      await raf.setPosition(pos);
      final peek = await raf.read(12);
      if (peek.isEmpty) return null;

      final idRes = _readEbmlVint(peek, 0, maskLeadingBit: false, maxLen: 4);
      if (idRes == null) return null;
      final sizeRes = _readEbmlVint(
        peek,
        idRes.$2,
        maskLeadingBit: true,
        maxLen: 8,
      );
      if (sizeRes == null) return null;
      return (idRes.$1, sizeRes.$1, pos + idRes.$2 + sizeRes.$2);
    }

    var cursor = 0;
    int? segmentStart;
    int segmentEnd = fileLength;
    for (var i = 0; i < 8 && cursor < fileLength; i++) {
      final el = await readElementHeaderAt(cursor);
      if (el == null) return null;
      final (id, size, dataStart) = el;
      if (id == 0x18538067) {
        segmentStart = dataStart;
        segmentEnd = size >= 0
            ? (dataStart + size).clamp(0, fileLength)
            : fileLength;
        break;
      }
      if (size < 0) break;
      cursor = dataStart + size;
    }
    if (segmentStart == null) return null;

    var timecodeScale = 1000000;
    double? rawDuration;
    final rawTags = <String, String>{};
    final tracks = <DiscoveredTrack>[];
    VideoTechnicalInfo? videoInfo;
    AudioTechnicalInfo? audioInfo;
    var sawInfo = false;
    var sawTracks = false;

    cursor = segmentStart;
    for (var i = 0; i < 64 && cursor < segmentEnd; i++) {
      final el = await readElementHeaderAt(cursor);
      if (el == null) break;
      final (id, size, dataStart) = el;
      // Stop once Clusters begin or both Info and Tracks are loaded.
      if (id == 0x1F43B675 || (sawInfo && sawTracks)) break;

      if (id == 0x1549A966 && size > 0 && size <= 1024 * 1024) {
        sawInfo = true;
        await raf.setPosition(dataStart);
        final infoBytes = await raf.read(size);
        _walkEbmlChildren(infoBytes, 0, infoBytes.length, (cid, cs, ce) {
          if (cid == 0x2AD7B1) {
            final v = _readEbmlUint(infoBytes, cs, ce);
            if (v > 0) timecodeScale = v;
          } else if (cid == 0x4489) {
            rawDuration = _readEbmlFloat(infoBytes, cs, ce);
          } else if (cid == 0x7BA9 && ce > cs) {
            final title = utf8
                .decode(infoBytes.sublist(cs, ce), allowMalformed: true)
                .trim();
            if (title.isNotEmpty) rawTags['title'] = title;
          }
        });
      } else if (id == 0x1654AE6B && size > 0 && size <= 2 * 1024 * 1024) {
        sawTracks = true;
        await raf.setPosition(dataStart);
        final tracksBytes = await raf.read(size);
        _walkEbmlChildren(tracksBytes, 0, tracksBytes.length, (cid, cs, ce) {
          if (cid != 0xAE) return;
          int? trackType;
          String? codecId;
          int? defaultDurationNs;
          int? width;
          int? height;
          double? sampleRate;
          int? channels;
          int? bitDepth;

          _walkEbmlChildren(tracksBytes, cs, ce, (tid, ts, te) {
            if (tid == 0x83) {
              trackType = _readEbmlUint(tracksBytes, ts, te);
            } else if (tid == 0x86) {
              codecId = ascii
                  .decode(tracksBytes.sublist(ts, te), allowInvalid: true)
                  .split('\u0000')
                  .first
                  .trim();
            } else if (tid == 0x23E383) {
              defaultDurationNs = _readEbmlUint(tracksBytes, ts, te);
            } else if (tid == 0xE0) {
              _walkEbmlChildren(tracksBytes, ts, te, (vid, vs, ve) {
                if (vid == 0xB0) {
                  width = _readEbmlUint(tracksBytes, vs, ve);
                } else if (vid == 0xBA) {
                  height = _readEbmlUint(tracksBytes, vs, ve);
                }
              });
            } else if (tid == 0xE1) {
              _walkEbmlChildren(tracksBytes, ts, te, (aid, as0, ae) {
                if (aid == 0xB5) {
                  sampleRate = _readEbmlFloat(tracksBytes, as0, ae);
                } else if (aid == 0x9F) {
                  channels = _readEbmlUint(tracksBytes, as0, ae);
                } else if (aid == 0x6264) {
                  bitDepth = _readEbmlUint(tracksBytes, as0, ae);
                }
              });
            }
          });

          final normalizedCodec = _normalizeMatroskaCodec(codecId);
          if (trackType == 1) {
            double? fps;
            if (defaultDurationNs != null && defaultDurationNs! > 0) {
              final computed = 1e9 / defaultDurationNs!;
              if (computed >= 0.5 && computed <= 240.0) {
                fps = double.parse(computed.toStringAsFixed(3));
              }
            }
            tracks.add(
              DiscoveredTrack(
                id: 'video-${tracks.length}',
                isVideo: true,
                codec: normalizedCodec,
                width: width,
                height: height,
                fps: fps,
              ),
            );
            videoInfo ??= VideoTechnicalInfo(
              codec: normalizedCodec,
              width: width,
              height: height,
              fps: fps,
            );
          } else if (trackType == 2) {
            final sr = sampleRate?.round();
            tracks.add(
              DiscoveredTrack(
                id: 'audio-${tracks.length}',
                isVideo: false,
                isAudio: true,
                codec: normalizedCodec,
                sampleRate: sr,
                channels: channels,
                bitsPerSample: bitDepth,
              ),
            );
            audioInfo ??= AudioTechnicalInfo(
              codec: normalizedCodec,
              sampleRate: sr,
              channels: channels,
              bitsPerSample: bitDepth,
            );
          }
        });
      }

      if (size < 0) break;
      cursor = dataStart + size;
    }

    final duration = (rawDuration != null && rawDuration! > 0)
        ? Duration(
            milliseconds: ((rawDuration! * timecodeScale) / 1000000.0).round(),
          )
        : Duration.zero;

    if (tracks.isEmpty && duration == Duration.zero && rawTags.isEmpty) {
      return null;
    }
    return DiscoveredMediaInfo(
      tracks: tracks,
      rawTags: rawTags,
      duration: duration,
      audioInfo: audioInfo,
      videoInfo: (videoInfo != null && !videoInfo!.isEmpty) ? videoInfo : null,
    );
  }

  static (int value, int length)? _readEbmlVint(
    Uint8List bytes,
    int offset, {
    required bool maskLeadingBit,
    required int maxLen,
  }) {
    if (offset >= bytes.length) return null;
    final first = bytes[offset];
    if (first == 0) return null;
    var len = 1;
    var mask = 0x80;
    while (len <= maxLen && (first & mask) == 0) {
      mask >>= 1;
      len++;
    }
    if (len > maxLen || offset + len > bytes.length) return null;
    var value = maskLeadingBit ? (first & (mask - 1)) : first;
    var allOnes = maskLeadingBit && value == (mask - 1);
    for (var i = 1; i < len; i++) {
      final b = bytes[offset + i];
      if (b != 0xFF) allOnes = false;
      value = (value << 8) | b;
    }
    if (maskLeadingBit && allOnes) {
      return (-1, len);
    }
    return (value, len);
  }

  static void _walkEbmlChildren(
    Uint8List bytes,
    int start,
    int end,
    void Function(int id, int dataStart, int dataEnd) onChild,
  ) {
    var pos = start;
    while (pos < end) {
      final idRes = _readEbmlVint(bytes, pos, maskLeadingBit: false, maxLen: 4);
      if (idRes == null) break;
      final sizeRes = _readEbmlVint(
        bytes,
        pos + idRes.$2,
        maskLeadingBit: true,
        maxLen: 8,
      );
      if (sizeRes == null || sizeRes.$1 < 0) break;
      final dataStart = pos + idRes.$2 + sizeRes.$2;
      final dataEnd = dataStart + sizeRes.$1;
      if (dataEnd > end) break;
      onChild(idRes.$1, dataStart, dataEnd);
      pos = dataEnd;
    }
  }

  static int _readEbmlUint(Uint8List bytes, int start, int end) {
    var value = 0;
    for (var i = start; i < end; i++) {
      value = (value << 8) | bytes[i];
    }
    return value;
  }

  static double? _readEbmlFloat(Uint8List bytes, int start, int end) {
    final len = end - start;
    if (len == 4) {
      return ByteData.sublistView(bytes, start, end).getFloat32(0, Endian.big);
    }
    if (len == 8) {
      return ByteData.sublistView(bytes, start, end).getFloat64(0, Endian.big);
    }
    return null;
  }

  static String? _normalizeMatroskaCodec(String? codecId) {
    if (codecId == null || codecId.isEmpty) return null;
    if (codecId.startsWith('V_MPEG4/ISO/AVC')) return 'h264';
    if (codecId.startsWith('V_MPEGH/ISO/HEVC')) return 'hevc';
    if (codecId.startsWith('V_VP9')) return 'vp9';
    if (codecId.startsWith('V_VP8')) return 'vp8';
    if (codecId.startsWith('V_AV1')) return 'av1';
    if (codecId.startsWith('V_MPEG2')) return 'mpeg2video';
    if (codecId.startsWith('V_MPEG4/ISO/')) return 'mpeg4';
    if (codecId.startsWith('A_AAC')) return 'aac';
    if (codecId.startsWith('A_OPUS')) return 'opus';
    if (codecId.startsWith('A_VORBIS')) return 'vorbis';
    if (codecId == 'A_AC3') return 'ac3';
    if (codecId == 'A_EAC3') return 'eac3';
    if (codecId == 'A_FLAC') return 'flac';
    if (codecId.startsWith('A_DTS')) return 'dts';
    if (codecId.startsWith('A_TRUEHD')) return 'truehd';
    if (codecId == 'A_MPEG/L3') return 'mp3';
    if (codecId.startsWith('A_PCM/')) return 'pcm';
    return codecId.toLowerCase();
  }

  Future<DiscoveredMediaInfo?> _parseOgg(
    RandomAccessFile raf,
    int fileLength,
  ) async {
    final packet = BytesBuilder(copy: false);
    var bytesRead = 0;
    var pos = 0;
    String? codec;
    int? sampleRate;
    int? channels;
    int? nominalBitrate;
    var opusPreSkip = 0;

    for (var page = 0; page < 512 && pos + 27 <= fileLength; page++) {
      final header = await raf.read(27);
      if (header.length != 27 ||
          header[0] != 0x4f ||
          header[1] != 0x67 ||
          header[2] != 0x67 ||
          header[3] != 0x53) {
        return null;
      }
      final segCount = header[26];
      final segments = await raf.read(segCount);
      if (segments.length != segCount) return null;
      var bodyLength = 0;
      for (var i = 0; i < segments.length; i++) {
        bodyLength += segments[i];
      }
      final body = await raf.read(bodyLength);
      if (body.length != bodyLength) return null;
      final pageSize = 27 + segments.length + bodyLength;
      pos += pageSize;
      bytesRead += pageSize;
      if (bytesRead > _maxTagBlockBytes) return null;

      var offset = 0;
      for (var i = 0; i < segments.length; i++) {
        final length = segments[i];
        packet.add(Uint8List.sublistView(body, offset, offset + length));
        offset += length;
        if (packet.length > _maxTagBlockBytes) return null;
        if (length == 255) continue;
        final bytes = packet.takeBytes();

        // Identification header (packet 0) for Opus or Vorbis.
        if (codec == null) {
          if (bytes.length >= 19 &&
              bytes[0] == 0x4F &&
              bytes[1] == 0x70 &&
              bytes[2] == 0x75 &&
              bytes[3] == 0x73 &&
              bytes[4] == 0x48 &&
              bytes[5] == 0x65 &&
              bytes[6] == 0x61 &&
              bytes[7] == 0x64) {
            codec = 'opus';
            channels = bytes[9];
            opusPreSkip = bytes[10] | (bytes[11] << 8);
            sampleRate = 48000;
            continue;
          }
          if (bytes.length >= 30 &&
              bytes[0] == 1 &&
              bytes[1] == 0x76 &&
              bytes[2] == 0x6F &&
              bytes[3] == 0x72 &&
              bytes[4] == 0x62 &&
              bytes[5] == 0x69 &&
              bytes[6] == 0x73) {
            codec = 'vorbis';
            channels = bytes[11];
            sampleRate = _readLittleEndianInt32At(bytes, 12);
            final nom = _readLittleEndianInt32At(bytes, 20);
            if (nom > 0) nominalBitrate = nom;
            continue;
          }
        }

        final vorbis =
            bytes.length >= 7 &&
            bytes[0] == 3 &&
            bytes[1] == 0x76 &&
            bytes[2] == 0x6F &&
            bytes[3] == 0x72 &&
            bytes[4] == 0x62 &&
            bytes[5] == 0x69 &&
            bytes[6] == 0x73;
        final opus =
            bytes.length >= 8 &&
            bytes[0] == 0x4F &&
            bytes[1] == 0x70 &&
            bytes[2] == 0x75 &&
            bytes[3] == 0x73 &&
            bytes[4] == 0x54 &&
            bytes[5] == 0x61 &&
            bytes[6] == 0x67 &&
            bytes[7] == 0x73;
        if (!vorbis && !opus) continue;

        final tags = <String, String>{};
        _parseVorbisComment(Uint8List.sublistView(bytes, vorbis ? 7 : 8), tags);
        Uint8List? artwork;
        for (final entry in tags.entries) {
          if (entry.key.toUpperCase() != 'METADATA_BLOCK_PICTURE' ||
              entry.value.length > _maxTagBlockBytes) {
            continue;
          }
          try {
            final picture = base64.decode(entry.value);
            if (picture.length <= _maxArtworkBytes) {
              artwork = _extractFlacPicture(picture);
            }
          } catch (_) {}
          break;
        }

        // Compute exact duration from the final OggS page's granule position.
        Duration duration = Duration.zero;
        int? bitrate = nominalBitrate;
        if (sampleRate != null && sampleRate > 0) {
          final granule = await _readOggLastGranule(raf, fileLength);
          if (granule != null && granule > 0) {
            final effectiveSamples = codec == 'opus'
                ? (granule - opusPreSkip)
                : granule;
            if (effectiveSamples > 0) {
              final micros = (effectiveSamples * 1000000 / sampleRate).round();
              duration = Duration(microseconds: micros);
              if (bitrate == null && micros > 0) {
                bitrate = (fileLength * 8 * 1000000 / micros).round();
              }
            }
          }
        }

        final audioInfo = codec != null
            ? AudioTechnicalInfo(
                codec: codec,
                sampleRate: sampleRate,
                channels: channels,
                bitrate: bitrate,
              )
            : null;

        return DiscoveredMediaInfo(
          tracks: <DiscoveredTrack>[
            DiscoveredTrack(
              id: 'audio',
              isVideo: false,
              isAudio: true,
              codec: codec,
              sampleRate: sampleRate,
              channels: channels,
            ),
          ],
          rawTags: tags,
          duration: duration,
          hasEmbeddedArtwork: artwork != null,
          embeddedArtworkBytes: artwork,
          audioInfo: audioInfo,
        );
      }
    }
    return null;
  }

  Future<int?> _readOggLastGranule(RandomAccessFile raf, int fileLength) async {
    final tailLen = fileLength < 65536 ? fileLength : 65536;
    if (tailLen < 27) return null;
    await raf.setPosition(fileLength - tailLen);
    final tail = await raf.read(tailLen);
    for (var i = tail.length - 27; i >= 0; i--) {
      if (tail[i] == 0x4F &&
          tail[i + 1] == 0x67 &&
          tail[i + 2] == 0x67 &&
          tail[i + 3] == 0x53 &&
          tail[i + 4] == 0) {
        final lo = _readLittleEndianInt32At(tail, i + 6);
        final hi = _readLittleEndianInt32At(tail, i + 10);
        // -1 (0xFFFFFFFF_FFFFFFFF) means no packets finish on this page.
        if (hi == 0xFFFFFFFF && lo == 0xFFFFFFFF) continue;
        if ((hi & 0x80000000) != 0) continue;
        final granule = (hi << 32) | lo;
        if (granule > 0) return granule;
      }
    }
    return null;
  }

  void _parseVorbisComment(Uint8List data, Map<String, String> outTags) {
    if (data.length < 8) return;
    final vendorLen = _readLittleEndianInt32At(data, 0);
    var offset = 4 + vendorLen;
    if (offset + 4 > data.length) return;

    final commentCount = _readLittleEndianInt32At(data, offset);
    offset += 4;

    for (var i = 0; i < commentCount && offset + 4 <= data.length; i++) {
      final len = _readLittleEndianInt32At(data, offset);
      offset += 4;
      if (len < 0 || offset + len > data.length) break;

      final commentStr = utf8.decode(
        Uint8List.sublistView(data, offset, offset + len),
        allowMalformed: true,
      );
      offset += len;

      final eqIdx = commentStr.indexOf('=');
      if (eqIdx > 0) {
        final key = commentStr.substring(0, eqIdx).trim();
        final val = commentStr.substring(eqIdx + 1).trim();
        outTags[key] = val;
      }
    }
  }

  Uint8List? _extractFlacPicture(Uint8List data) {
    try {
      if (data.length < 32) return null;
      var offset = 4; // Skip picture type
      final mimeLen = _readBigEndianInt32At(data, offset);
      offset += 4 + mimeLen;
      if (offset + 4 > data.length) return null;

      final descLen = _readBigEndianInt32At(data, offset);
      offset += 4 + descLen;
      offset += 16; // Skip width, height, depth, colors
      if (offset + 4 > data.length) return null;

      final dataLen = _readBigEndianInt32At(data, offset);
      offset += 4;
      if (dataLen <= 0 || offset + dataLen > data.length) return null;

      return Uint8List.sublistView(data, offset, offset + dataLen);
    } catch (_) {
      return null;
    }
  }

  void _searchMp4Ilst(
    Uint8List moov,
    Map<String, String> outTags,
    void Function(Uint8List artwork) onArtwork,
  ) {
    // Walk structured MP4 boxes (`moov -> udta -> meta (+4) -> ilst`) instead
    // of brute-force scanning up to 16 MiB byte-by-byte and triple-copying
    // multi-MB cover artwork buffers.
    void parseIlst(int ilstStart, int ilstEnd) {
      _walkMp4Boxes(moov, ilstStart, ilstEnd, (atomName, itemStart, itemEnd) {
        _walkMp4Boxes(moov, itemStart, itemEnd, (childType, dStart, dEnd) {
          if (childType != 'data' || dStart + 8 > dEnd) return;
          final payloadStart = dStart + 8;
          final payloadLen = dEnd - payloadStart;
          if (payloadLen <= 0) return;
          final payload = Uint8List.sublistView(moov, payloadStart, dEnd);
          if (atomName == 'covr') {
            if (payloadLen <= _maxArtworkBytes) onArtwork(payload);
          } else if ((atomName == 'trkn' || atomName == 'disk') &&
              payloadLen >= 6) {
            final number = (payload[2] << 8) | payload[3];
            final total = (payload[4] << 8) | payload[5];
            if (number > 0) {
              outTags[atomName] = total > 0 ? '$number/$total' : '$number';
            }
          } else if (payloadLen <= 1024 * 1024) {
            final text = utf8.decode(payload, allowMalformed: true).trim();
            if (text.isNotEmpty) {
              outTags[atomName] = text;
            }
          }
        });
      });
    }

    var foundIlst = false;
    _walkMp4Boxes(moov, 0, moov.length, (type, start, end) {
      if (type == 'udta') {
        _walkMp4Boxes(moov, start, end, (uType, uStart, uEnd) {
          if (uType == 'meta' && uStart + 4 <= uEnd) {
            _walkMp4Boxes(moov, uStart + 4, uEnd, (mType, mStart, mEnd) {
              if (mType == 'ilst') {
                foundIlst = true;
                parseIlst(mStart, mEnd);
              }
            });
          } else if (uType == 'ilst') {
            foundIlst = true;
            parseIlst(uStart, uEnd);
          }
        });
      } else if (type == 'meta' && start + 4 <= end) {
        _walkMp4Boxes(moov, start + 4, end, (mType, mStart, mEnd) {
          if (mType == 'ilst') {
            foundIlst = true;
            parseIlst(mStart, mEnd);
          }
        });
      }
    });

    if (foundIlst) return;
    // Fallback for non-standard nesting where `ilst` lives outside `udta/meta`.
    final ilstIdx = _indexOfSublist(moov, const [0x69, 0x6C, 0x73, 0x74]);
    if (ilstIdx < 4) return;
    final ilstLen = _readBigEndianInt32At(moov, ilstIdx - 4);
    final ilstEnd = (ilstIdx - 4 + ilstLen).clamp(0, moov.length);
    parseIlst(ilstIdx + 4, ilstEnd);
  }

  static String? _decodeId3Text(Uint8List bytes) {
    if (bytes.isEmpty) return null;
    final encoding = bytes[0];
    final content = Uint8List.sublistView(bytes, 1);
    try {
      if (encoding == 1 || encoding == 2) {
        var offset = 0;
        var littleEndian = false;
        if (content.length >= 2 && content[0] == 0xff && content[1] == 0xfe) {
          littleEndian = true;
          offset = 2;
        } else if (content.length >= 2 &&
            content[0] == 0xfe &&
            content[1] == 0xff) {
          offset = 2;
        }
        final units = <int>[];
        for (var i = offset; i + 1 < content.length; i += 2) {
          final unit = littleEndian
              ? content[i] | (content[i + 1] << 8)
              : (content[i] << 8) | content[i + 1];
          if (unit == 0) break;
          units.add(unit);
        }
        return String.fromCharCodes(units).trim();
      }
      final text = encoding == 0
          ? latin1.decode(content)
          : utf8.decode(content, allowMalformed: true);
      return text.split('\u0000').first.trim();
    } catch (_) {
      return null;
    }
  }

  static Uint8List? _extractId3ApicBytes(
    Uint8List bytes, {
    bool version22 = false,
  }) {
    try {
      if (bytes.length < 5) return null;
      final encoding = bytes[0];
      var offset = 1;
      if (version22) {
        offset += 3; // ID3v2.2 stores a three-byte image format.
      } else {
        while (offset < bytes.length && bytes[offset] != 0) {
          offset++;
        }
        offset++; // MIME terminator
      }
      if (offset >= bytes.length) return null;
      offset++; // skip picture type
      if (encoding == 1 || encoding == 2) {
        while (offset + 1 < bytes.length &&
            (bytes[offset] != 0 || bytes[offset + 1] != 0)) {
          offset += 2;
        }
        offset += 2;
      } else {
        while (offset < bytes.length && bytes[offset] != 0) {
          offset++;
        }
        offset++;
      }
      if (offset < bytes.length) {
        final length = bytes.length - offset;
        if (length <= _maxArtworkBytes) return bytes.sublist(offset);
      }
    } catch (_) {}
    return null;
  }

  static int _readSyncSafeIntAt(Uint8List bytes, int offset) {
    return ((bytes[offset] & 0x7F) << 21) |
        ((bytes[offset + 1] & 0x7F) << 14) |
        ((bytes[offset + 2] & 0x7F) << 7) |
        (bytes[offset + 3] & 0x7F);
  }

  static int _readBigEndianInt32At(Uint8List bytes, int offset) {
    return (bytes[offset] << 24) |
        (bytes[offset + 1] << 16) |
        (bytes[offset + 2] << 8) |
        bytes[offset + 3];
  }

  static int _readLittleEndianInt32At(Uint8List bytes, int offset) {
    return (bytes[offset + 3] << 24) |
        (bytes[offset + 2] << 16) |
        (bytes[offset + 1] << 8) |
        bytes[offset];
  }

  static int _indexOfSublist(Uint8List list, List<int> pattern) {
    if (pattern.isEmpty || list.length < pattern.length) return -1;
    for (var i = 0; i <= list.length - pattern.length; i++) {
      var found = true;
      for (var j = 0; j < pattern.length; j++) {
        if (list[i + j] != pattern[j]) {
          found = false;
          break;
        }
      }
      if (found) return i;
    }
    return -1;
  }
}

/// MediaKit based probe engine using libmpv headless Player.
