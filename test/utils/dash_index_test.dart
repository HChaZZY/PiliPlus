import 'dart:typed_data';

import 'package:PiliPlus/services/dash_index.dart';
import 'package:flutter_test/flutter_test.dart';

const _base = {'Initialization': '0-15', 'indexRange': '16-71'};
const _wideBase = {'initialization': '0-15', 'index_range': '16-75'};

ByteData _v0() => ByteData(80)
  ..setUint32(0, 16)
  ..setUint32(4, 0x66747970)
  ..setUint32(16, 56)
  ..setUint32(20, 0x73696478)
  ..setUint32(28, 1)
  ..setUint32(32, 1000)
  ..setUint32(36, 500)
  ..setUint32(40, 8)
  ..setUint16(46, 2)
  ..setUint32(48, 100)
  ..setUint32(52, 1500)
  ..setUint32(56, 0x90000000)
  ..setUint32(60, 250)
  ..setUint32(64, 2000)
  ..setUint32(68, 0x90000000)
  ..setUint32(72, 8)
  ..setUint32(76, 0x66726565);

ByteData _v1() => ByteData(76)
  ..setUint32(0, 16)
  ..setUint32(4, 0x66747970)
  ..setUint32(16, 1)
  ..setUint32(20, 0x73696478)
  ..setUint64(24, 60)
  ..setUint32(32, 0x01000000)
  ..setUint32(36, 1)
  ..setUint32(40, 90000)
  ..setUint64(44, 5_400_000_000)
  ..setUint64(52, 0x100000003)
  ..setUint16(62, 1)
  ..setUint32(64, 1024)
  ..setUint32(68, 3003)
  ..setUint32(72, 0x90000000);

void main() {
  test('header length includes the last index byte in all field styles', () {
    expect(DashIndex.headerLength(_base), 72);
    expect(DashIndex.headerLength(_wideBase), 76);
    expect(
      DashIndex.headerLength({'Initialization': '0-15', 'IndexRange': '24-99'}),
      100,
    );
    expect(DashIndex.headerLength(_base, limit: 72), 72);
    expect(DashIndex.headerLength(_base, limit: 71), 0);
  });

  test('incomplete, overlapping or invalid byte ranges disable indexing', () {
    for (final base in <Map?>[
      null,
      {},
      {'Initialization': '0-15'},
      {'indexRange': '16-71'},
      {..._base, 'indexRange': '15-71'},
      {..._base, 'indexRange': '71-16'},
      {..._base, 'indexRange': '16-262144'},
      {..._base, 'indexRange': '16-99999999999999999999'},
      {..._base, 'indexRange': '16-71x'},
      {..._base, 'Initialization': '-1-15'},
      {..._base, 'Initialization': 15},
    ]) {
      expect(DashIndex.headerLength(base), 0, reason: '$base');
      expect(
        DashIndex.parse(base, Uint8List.sublistView(_v0()), total: 430),
        isNull,
        reason: '$base',
      );
    }
  });

  test('v0 uses half-open presentation times and inclusive media bytes', () {
    final prefix = Uint8List.sublistView(_v0(), 0, 72);
    final index = DashIndex.parse(_base, prefix, total: 430)!;
    expect(index.rangeAt(const Duration(microseconds: -1)), isNull);
    expect(index.rangeAt(const Duration(milliseconds: 499)), isNull);
    expect(index.rangeAt(const Duration(milliseconds: 500)), (
      start: 80,
      end: 179,
    ));
    expect(index.rangeAt(const Duration(microseconds: 1999999)), (
      start: 80,
      end: 179,
    ));
    expect(index.rangeAt(const Duration(seconds: 2)), (start: 180, end: 429));
    expect(index.rangeAt(const Duration(seconds: 4)), isNull);
    expect(
      index.rangeAt(const Duration(microseconds: 0x7fffffffffffffff)),
      isNull,
    );
  });

  test('zero offsets start at the first byte after the index', () {
    final bytes = _v0()
      ..setUint32(36, 0)
      ..setUint32(40, 0);
    final prefix = Uint8List.sublistView(bytes, 0, 72);
    final index = DashIndex.parse(_base, prefix, total: 422)!;
    expect(index.rangeAt(Duration.zero), (start: 72, end: 171));
  });

  test(
    'first_offset is relative to the SIDX end, not the prefix or index range',
    () {
      final bytes = Uint8List(100)
        ..setRange(7, 87, Uint8List.sublistView(_v0()));
      final prefix = Uint8List.sublistView(bytes, 7);
      final index = DashIndex.parse(
        {..._base, 'indexRange': '16-79'},
        prefix,
        total: 430,
      )!;
      expect(index.rangeAt(const Duration(seconds: 1)), (start: 80, end: 179));
    },
  );

  test('v1 extended box, 64-bit fields and fractional tick boundaries', () {
    const start = 76 + 0x100000003;
    final index = DashIndex.parse(
      _wideBase,
      Uint8List.sublistView(_v1()),
      total: start + 1024,
    )!;
    const begin = Duration(seconds: 60000);
    const segment = (start: start, end: start + 1023);
    expect(index.rangeAt(begin - const Duration(microseconds: 1)), isNull);
    expect(index.rangeAt(begin), segment);
    expect(index.rangeAt(begin + const Duration(microseconds: 33366)), segment);
    expect(index.rangeAt(begin + const Duration(microseconds: 33367)), isNull);
  });

  test('rejects truncation and references past the file end', () {
    final bytes = _v0();
    for (var length = 0; length < 72; length++) {
      final prefix = Uint8List.sublistView(bytes, 0, length);
      expect(DashIndex.parse(_base, prefix, total: 430), isNull);
    }
    final prefix = Uint8List.sublistView(bytes);
    expect(DashIndex.parse(_base, prefix, total: 429), isNull);
    expect(DashIndex.parse(_base, prefix, total: 0), isNull);
  });

  test('rejects malformed or unsupported boxes and references', () {
    for (final (field, value) in [
      (16, 0),
      (16, 7),
      (16, 55),
      (16, 57),
      (20, 0x66726565),
      (24, 0x02000000),
      (24, 1),
      (32, 0),
      (40, 0xffffffff),
      (44, 0),
      (44, 0x00010002),
      (44, 0xffff),
      (48, 0),
      (64, 0),
    ]) {
      final bytes = _v0()..setUint32(field, value);
      expect(
        DashIndex.parse(_base, Uint8List.sublistView(bytes), total: 430),
        isNull,
        reason: 'field $field = $value',
      );
    }
  });

  test('rejects nested references and ambiguous multiple index boxes', () {
    final nested = _v0()..setUint32(60, 0x800000fa);
    expect(
      DashIndex.parse(_base, Uint8List.sublistView(nested), total: 0x200000000),
      isNull,
    );
    final box = Uint8List.sublistView(_v0(), 0, 72);
    final prefix = Uint8List(128)
      ..setRange(0, 72, box)
      ..setRange(72, 128, box, 16);
    expect(
      DashIndex.parse({..._base, 'indexRange': '16-127'}, prefix, total: 500),
      isNull,
    );
  });

  test(
    'invalid 64-bit lengths, offsets and overflowing timestamps are rejected',
    () {
      for (final field in [24, 44, 52]) {
        final bytes = _v1()..setUint64(field, 0x7fffffffffffffff);
        expect(
          DashIndex.parse(
            _wideBase,
            Uint8List.sublistView(bytes),
            total: 0x200000000,
          ),
          isNull,
        );
      }
    },
  );
}
