import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:allmodiary/data/database.dart';
import 'package:allmodiary/data/store.dart';
import 'package:allmodiary/services/cache_leftovers.dart';
import 'package:allmodiary/services/image_service.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';

/// The system picker, handing over the file at [path].
class _Picker extends Fake implements ImagePicker {
  _Picker(this.path);

  final String path;

  @override
  Future<XFile?> pickImage({
    required ImageSource source,
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    bool requestFullMetadata = true,
  }) async => XFile(path);
}

/// Shrinking without a phone: the picture comes back as it went in, or it fails.
class _Compress extends Fake implements FlutterImageCompressPlatform {
  bool fail = false;

  @override
  Future<Uint8List> compressWithList(
    Uint8List image, {
    int minWidth = 1920,
    int minHeight = 1080,
    int quality = 95,
    int rotate = 0,
    int inSampleSize = 1,
    bool autoCorrectionAngle = true,
    CompressFormat format = CompressFormat.jpeg,
    bool keepExif = false,
  }) async {
    if (fail) throw StateError('cannot shrink');
    return image;
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late Directory dir, cache;
  late Store store;
  late _Compress compress;
  late FlutterImageCompressPlatform phone;
  const screen = ui.Size(1080, 2400);

  setUp(() {
    dir = Directory.systemTemp.createTempSync('amd_image_');
    cache = Directory('${dir.path}/cache')..createSync();
    store = Store(AppDb(NativeDatabase.memory()), imagesDir: Directory('${dir.path}/images'));
    phone = FlutterImageCompressPlatform.instance;
    FlutterImageCompressPlatform.instance = compress = _Compress();
  });

  tearDown(() async {
    FlutterImageCompressPlatform.instance = phone;
    await store.db.close();
    dir.deleteSync(recursive: true);
  });

  /// A picture the way Android's picker hands it over: a copy in a folder of its own under the
  /// cache folder.
  Future<File> pickedCopy() async {
    final image = await createTestImage(width: 40, height: 30);
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    return File('${cache.path}/3f2b8c1e-9a4d-4c7b-8e21-0d5f6a7b8c9d/IMG_0001.png')
      ..createSync(recursive: true)
      ..writeAsBytesSync(png.buffer.asUint8List());
  }

  ImageService serviceFor(File copy) =>
      ImageService(store, picker: _Picker(copy.path), leftovers: CacheLeftovers(() async => cache));

  test('adding a picture stores it, and the picker\'s copy of the original doesn\'t stay', () async {
    final copy = await pickedCopy();
    final ref = (await serviceFor(copy).pick(screen))!;
    expect((ref.width, ref.height), (40, 30));
    expect(store.imageFile(ref.id).existsSync(), isTrue);
    expect(cache.listSync(), isEmpty);
  });

  test('a picture that can\'t be shrunk isn\'t stored, and its copy doesn\'t stay either', () async {
    final copy = await pickedCopy();
    compress.fail = true;
    await expectLater(serviceFor(copy).pick(screen), throwsStateError);
    expect(cache.listSync(), isEmpty);
  });
}
