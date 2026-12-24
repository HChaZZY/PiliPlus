import 'dart:typed_data';

import 'package:collection/collection.dart' show lowerBound;

final class DashIndex {
  DashIndex._(this._timescale, this._times, this._offsets);

  final int _timescale;
  final Int64List _times;
  final Int64List _offsets;

  static const _headerLimit = 256 * 1024;
  static const _sidx = 0x73696478;
  static final _rangePattern = RegExp(r'^(\d{1,19})-(\d{1,19})$');

  static ({int start, int end})? _range(Object? value) {
    if (value is! String) return null;
    final match = _rangePattern.firstMatch(value);
    if (match == null) return null;
    final start = int.tryParse(match[1]!);
    final end = int.tryParse(match[2]!);
    if (start == null || end == null || start > end) return null;
    return (start: start, end: end);
  }

  static ({int start, int end})? _indexRange(Map? base, int limit) {
    if (base == null) return null;
    final init = _range(base['Initialization'] ?? base['initialization']);
    final index = _range(
      base['indexRange'] ?? base['IndexRange'] ?? base['index_range'],
    );
    if (init == null ||
        index == null ||
        init.end >= index.start ||
        index.end >= limit) {
      return null;
    }
    return index;
  }

  static int headerLength(Map? segmentBase, {int limit = _headerLimit}) {
    final index = _indexRange(segmentBase, limit);
    return index == null ? 0 : index.end + 1;
  }

  static DashIndex? parse(
    Map? segmentBase,
    Uint8List prefix, {
    required int total,
  }) {
    final range = _indexRange(segmentBase, _headerLimit);
    if (range == null || range.end >= prefix.length || prefix.length > total) {
      return null;
    }
    final data = ByteData.sublistView(prefix);
    DashIndex? result;
    var cursor = range.start;
    while (cursor <= range.end) {
      final remaining = range.end + 1 - cursor;
      if (remaining < 8) return null;
      var size = data.getUint32(cursor);
      final header = size == 1 ? 16 : 8;
      if (remaining < header) return null;
      if (size == 1) size = data.getUint64(cursor + 8);
      if (size < header || size > remaining) return null;
      final next = cursor + size;
      if (data.getUint32(cursor + 4) == _sidx) {
        if (result != null) return null;
        final box = ByteData.sublistView(prefix, cursor + header, next);
        result = _readIndex(box, next, total);
        if (result == null) return null;
      }
      cursor = next;
    }
    return result;
  }

  static DashIndex? _readIndex(ByteData box, int boxEnd, int total) {
    if (box.lengthInBytes < 24) return null;
    final versionFlags = box.getUint32(0);
    if (versionFlags != 0 && versionFlags != 0x01000000) return null;
    final wide = versionFlags != 0;
    final header = wide ? 32 : 24;
    if (box.lengthInBytes < header) return null;
    final scale = box.getUint32(8);
    final count = box.getUint16(header - 2);
    if (scale == 0 ||
        count == 0 ||
        box.getUint16(header - 4) != 0 ||
        box.lengthInBytes != header + count * 12) {
      return null;
    }
    final earliest = wide ? box.getUint64(12) : box.getUint32(12);
    final offset = wide ? box.getUint64(20) : box.getUint32(16);
    if (earliest < 0 || offset < 0 || offset > total - boxEnd) return null;

    final times = Int64List(count + 1)..[0] = earliest;
    final offsets = Int64List(count + 1)..[0] = boxEnd + offset;
    for (var i = 0; i < count; i++) {
      final entry = header + i * 12;
      final size = box.getUint32(entry);
      final duration = box.getUint32(entry + 4);
      if (size == 0 ||
          size & 0x80000000 != 0 ||
          size > total - offsets[i] ||
          duration == 0 ||
          duration > 0x7fffffffffffffff - times[i]) {
        return null;
      }
      times[i + 1] = times[i] + duration;
      offsets[i + 1] = offsets[i] + size;
    }
    return DashIndex._(scale, times, offsets);
  }

  ({int start, int end})? rangeAt(Duration position) {
    if (position.isNegative) return null;
    final scaled =
        BigInt.from(position.inMicroseconds) * BigInt.from(_timescale);
    final ticks = (scaled ~/ BigInt.from(Duration.microsecondsPerSecond))
        .toInt();
    if (ticks < _times.first || ticks >= _times.last) return null;
    final next = lowerBound(_times, ticks + 1);
    return (start: _offsets[next - 1], end: _offsets[next] - 1);
  }
}
