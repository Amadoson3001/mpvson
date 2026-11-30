import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Bundled real-time GLSL upscaling shaders.
enum UpscalingShaderId {
  fsr('FSR.glsl'),
  fsrcnnx8('FSRCNNX_x2_8-0-4-1.glsl'),
  anime4kUpscaleM('Anime4K_Upscale_CNN_x2_M.glsl'),
  anime4kRestoreM('Anime4K_Restore_CNN_M.glsl'),
  anime4kClampHighlights('Anime4K_Clamp_Highlights.glsl'),
  casScaled('CAS-scaled.glsl');

  const UpscalingShaderId(this.filename);

  final String filename;

  String get assetPath => 'assets/shaders/$filename';
}

/// Extracts bundled GLSL upscaling shaders to disk once so libmpv can load
/// them via `glsl-shaders`.
class UpscalingShaderStore {
  UpscalingShaderStore({
    AssetBundle? bundle,
    Future<Directory> Function()? baseDirectoryProvider,
  }) : _bundle = bundle, // ignore: prefer_initializing_formals
       _baseDirectoryProvider =
           baseDirectoryProvider; // ignore: prefer_initializing_formals

  static const String _shaderSubdir = 'v3';

  static final RegExp _sharpnessDefinePattern = RegExp(
    r'#define\s+SHARPNESS\s+[0-9.]+',
  );

  final AssetBundle? _bundle;
  final Future<Directory> Function()? _baseDirectoryProvider;
  final Map<String, String> _resolvedPaths = <String, String>{};

  AssetBundle get _effectiveBundle => _bundle ?? rootBundle;

  /// Resolves absolute filesystem paths for [ids] in order, parameterizing
  /// sharpening shaders using [intensity] (`0.0` to `1.0`).
  ///
  /// Returns an empty list on asset or I/O failure so playback never fails.
  Future<List<String>> resolvePaths(
    List<UpscalingShaderId> ids, {
    double intensity = 0.5,
  }) async {
    if (ids.isEmpty) return const <String>[];
    final step = (intensity.clamp(0.0, 1.0) * 10).round();
    final paths = <String>[];
    for (final id in ids) {
      final path = await _ensureExtracted(id, intensityStep: step);
      if (path == null) {
        return const <String>[];
      }
      paths.add(path);
    }
    return List<String>.unmodifiable(paths);
  }

  Future<String?> _ensureExtracted(
    UpscalingShaderId id, {
    required int intensityStep,
  }) async {
    final isParameterized =
        id == UpscalingShaderId.fsr || id == UpscalingShaderId.casScaled;
    final outputFilename = isParameterized
        ? _parameterizedFilename(id, intensityStep)
        : id.filename;
    final cacheKey = outputFilename;
    final cached = _resolvedPaths[cacheKey];
    if (cached != null && await File(cached).exists()) {
      return cached;
    }

    try {
      final data = await _effectiveBundle.load(id.assetPath);
      final rawBytes = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      final List<int> bytes = isParameterized
          ? utf8.encode(
              _applyIntensity(
                id,
                utf8.decode(rawBytes),
                intensityStep: intensityStep,
              ),
            )
          : rawBytes;
      final dir = await _shaderDirectory();
      await dir.create(recursive: true);
      final file = File(p.join(dir.path, outputFilename));
      if (!await file.exists() || await file.length() != bytes.length) {
        await file.writeAsBytes(bytes, flush: true);
      }
      _resolvedPaths[cacheKey] = file.path;
      return file.path;
    } on Object {
      return null;
    }
  }

  static String _parameterizedFilename(UpscalingShaderId id, int step) {
    final base = p.basenameWithoutExtension(id.filename);
    final ext = p.extension(id.filename);
    return '${base}_i$step$ext';
  }

  static String _applyIntensity(
    UpscalingShaderId id,
    String source, {
    required int intensityStep,
  }) {
    if (id == UpscalingShaderId.fsr) {
      // In AMD RCAS, 0.0 is maximum sharpness and higher values soften.
      final rcasSharpness = (1.5 - intensityStep * 0.115).clamp(0.35, 1.5);
      return source.replaceFirst(
        _sharpnessDefinePattern,
        '#define SHARPNESS ${rcasSharpness.toStringAsFixed(2)}',
      );
    }
    if (id == UpscalingShaderId.casScaled) {
      // Gentle CAS sharpening for steps 6..10 without halos.
      final casSharpness = ((intensityStep - 5) * 0.13).clamp(0.10, 0.65);
      return source.replaceFirst(
        _sharpnessDefinePattern,
        '#define SHARPNESS ${casSharpness.toStringAsFixed(2)}',
      );
    }
    return source;
  }

  Future<Directory> _shaderDirectory() async {
    final base = _baseDirectoryProvider != null
        ? await _baseDirectoryProvider()
        : Directory(
            p.join(
              (await getApplicationSupportDirectory()).path,
              'mpvson',
            ),
          );
    return Directory(p.join(base.path, 'shaders', _shaderSubdir));
  }
}
