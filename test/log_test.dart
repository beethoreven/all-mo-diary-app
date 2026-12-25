import 'dart:convert';
import 'dart:io';

import 'package:allmodiary/core/log.dart';
import 'package:allmodiary/data/database.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('one log message is cut at 300 characters; feedback attachments are kept whole', () {
    final long = List.filled(100, 'line of logcat text').join('\n');
    expect(AppLog.redact(long).length, 301, reason: '300 characters and the ellipsis');
    final whole = AppLog.redact(long, maxLength: null);
    expect(whole, long);
    expect(AppLog.redact('mail me at someone@example.com', maxLength: null), 'mail me at [email]',
        reason: 'keeping it whole still masks personal data');
  });

  group('an error is logged by its first line: what went wrong and where, without the text it went wrong on', () {
    late Directory dir;

    setUp(() async {
      AppLog.debugReset();
      dir = Directory.systemTemp.createTempSync('amd_log_');
      await AppLog.init(dir.path);
    });
    tearDown(() {
      AppLog.debugReset();
      dir.deleteSync(recursive: true);
    });

    Future<Map<String, Object?>> logged(Object error, StackTrace stack) async {
      AppLog.error('test.failed', error, stack);
      return (await AppLog.recent()).single;
    }

    test('text that isn\'t JSON', () async {
      try {
        jsonDecode('{"diaries": [{"title": 今天和小美去看海}]}');
        fail('not JSON');
      } on FormatException catch (e, stack) {
        expect('$e', contains('小美'), reason: 'the error itself quotes the text');
        final line = await logged(e, stack);
        expect(line['type'], 'FormatException');
        expect(line['msg'], matches(RegExp(r'^FormatException: .*character \d+\)$')));
        expect(jsonEncode(line), isNot(contains('小美')));
      }
    });

    test('a write the database refused', () async {
      final db = AppDb(NativeDatabase.memory());
      addTearDown(db.close);
      await db.customStatement('CREATE TABLE short (title TEXT CHECK (length(title) < 3))');
      try {
        await db.customStatement('INSERT INTO short VALUES (?)', ['今天和小美去看海']);
        fail('refused');
      } on SqliteException catch (e, stack) {
        expect('$e', contains('小美'), reason: 'the error itself quotes what was written');
        final line = await logged(e, stack);
        expect(line['type'], 'SqliteException');
        expect(line['msg'], contains('CHECK constraint failed'));
        expect(jsonEncode(line), isNot(contains('小美')));
      }
    });
  });
}
