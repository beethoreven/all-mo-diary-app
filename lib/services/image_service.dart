import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:image_picker/image_picker.dart';

import '../core/constants.dart';
import '../core/log.dart';
import '../data/store.dart';
import '../domain/diary.dart';
import 'cache_leftovers.dart';

/// What came back from the photo library: the picker's copies, nothing is stored yet.
class PickedImages {
  const PickedImages(this.paths, {this.over = 0});

  /// In the order they were chosen.
  final List<String> paths;

  /// How many were chosen beyond [Limits.imagesAtOnce]; these are left out.
  final int over;

  /// What to tell the user after adding them; null when every one was added.
  String? summary({required int failed}) {
    if (failed > 0 && failed == paths.length && over == 0) return '加入圖片沒有成功，請再試一次';
    final parts = [
      if (over > 0) '一次最多加入 ${Limits.imagesAtOnce} 張，多選的 $over 張沒有加入',
      if (failed > 0) '有 $failed 張沒有加入，請再試一次',
    ];
    return parts.isEmpty ? null : parts.join('。');
  }
}

/// Adding pictures to a diary.
///
/// - Only from the phone's photo library (the system picker; no permission to read the whole library).
/// - Whatever the original size: height = 1/3 of the screen height, width by the original ratio;
///   if that is wider than the screen, width = screen width instead. The stored file *is* the
///   shrunk one; zooming in later shows that same file.
/// - Turned upright by its orientation tag first, then saved as JPEG without EXIF (no location).
/// - The picker's copy of the original doesn't stay on the phone (cache_leftovers.dart).
class ImageService {
  ImageService(this.store, {ImagePicker? picker, this._leftovers = const CacheLeftovers()})
      : _picker = picker ?? ImagePicker();

  final Store store;
  final ImagePicker _picker;
  final CacheLeftovers _leftovers;

  static const quality = 85;

  /// Lets the user pick up to [Limits.imagesAtOnce]. Nothing in it when they back out. Hand it to
  /// [discard] when done with it.
  ///
  /// Not every Android version's picker keeps to the limit, so more can come back than asked for.
  Future<PickedImages> pick() async {
    final chosen = [
      for (final x in await _picker.pickMultiImage(limit: Limits.imagesAtOnce, requestFullMetadata: false)) x.path,
    ];
    for (final path in chosen.skip(Limits.imagesAtOnce)) {
      await _leftovers.removePicked(path);
    }
    // All of them out of the cache folder at once: the last waits until the others are shrunk.
    final taken = [for (final path in chosen.take(Limits.imagesAtOnce)) await _leftovers.take(path)];
    return PickedImages(taken, over: max(0, chosen.length - Limits.imagesAtOnce));
  }

  /// The full-size originals, EXIF included, whether they were stored or not.
  Future<void> discard(PickedImages picked) async {
    for (final path in picked.paths) {
      await _leftovers.removePicked(path);
    }
  }

  /// Stores [picked] one after the other (several large photos at once would take too much memory), in the
  /// same order. One that fails is left out and doesn't stop the others. [screen] is the screen size in
  /// physical pixels; [onDone] hears how many are finished.
  Future<List<ImageRef>> addAll(PickedImages picked, ui.Size screen, {void Function(int done)? onDone}) async {
    final added = <ImageRef>[];
    for (final (i, path) in picked.paths.indexed) {
      try {
        added.add(await storeShrunk(await File(path).readAsBytes(), screen));
      } catch (e, st) {
        AppLog.error('image.add_failed', e, st);
      }
      onDone?.call(i + 1);
    }
    return added;
  }

  /// The pixel size to store a [width]×[height] (upright) picture at on a [screen]-sized display.
  static ({int width, int height}) targetSize(int width, int height, ui.Size screen) {
    var h = screen.height / 3;
    var w = width * h / height;
    if (w > screen.width) {
      w = screen.width;
      h = height * w / width;
    }
    // Never enlarge a picture that is already smaller.
    if (h > height) return (width: width, height: height);
    return (width: w.round().clamp(1, width), height: h.round().clamp(1, height));
  }

  Future<ImageRef> storeShrunk(Uint8List original, ui.Size screen) async {
    // Pass 1: upright it and drop EXIF without resizing. The plugin resizes *before* rotating and
    // only knows the raw (unrotated) size, so the exact target can only be computed afterwards.
    final upright = await FlutterImageCompress.compressWithList(
      original,
      minWidth: 1 << 15,
      minHeight: 1 << 15,
      quality: 95,
      autoCorrectionAngle: true,
      keepExif: false,
      format: CompressFormat.jpeg,
    );
    final size = await _decodeSize(upright);
    final target = targetSize(size.width, size.height, screen);
    // Pass 2: resize. The plugin divides both sides by max(1, min(width/minWidth, height/minHeight)),
    // so giving both target sides (same ratio as the picture) lands on the target.
    final shrunk = await FlutterImageCompress.compressWithList(
      upright,
      minWidth: target.width,
      minHeight: target.height,
      quality: quality,
      autoCorrectionAngle: false,
      keepExif: false,
      format: CompressFormat.jpeg,
    );
    final finalSize = await _decodeSize(shrunk);
    final id = Store.newId();
    final file = store.imageFile(id);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(shrunk, flush: true);
    await store.addImage(id);
    return ImageRef(id, finalSize.width, finalSize.height);
  }

  static Future<({int width, int height})> _decodeSize(Uint8List bytes) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    final size = (width: descriptor.width, height: descriptor.height);
    descriptor.dispose();
    buffer.dispose();
    return size;
  }
}
