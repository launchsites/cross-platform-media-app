import 'dart:convert';
import 'package:crypto/crypto.dart';

/// Half-open UTC intervals. Never use Telegram posting dates for alignment.
class Span {
  const Span(this.start, this.end);
  final int start, end;
  int get length => end - start;
  Span? intersect(Span other) {
    final a = start > other.start ? start : other.start;
    final b = end < other.end ? end : other.end;
    return b > a ? Span(a, b) : null;
  }

  DateTime get utc => DateTime.fromMicrosecondsSinceEpoch(start, isUtc: true);
}

class HighlightMark extends Span {
  HighlightMark(super.start, super.end, this.author, {this.title = ''}) {
    if (start < 946684800000000 ||
        end > 4102444800000000 ||
        length <= 0 ||
        length > const Duration(hours: 6).inMicroseconds ||
        author.trim().isEmpty ||
        author.length > 128 ||
        title.length > 80 ||
        RegExp(
          r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]',
        ).hasMatch(author + title)) {
      throw const FormatException('Invalid clip');
    }
  }
  final String author, title;
  List<Object> get data => [start, end, author, title];
  String get id => sha256.convert(utf8.encode(jsonEncode(data))).toString();
  static HighlightMark? parse(Object? data) {
    if (data is! List ||
        data.length != 4 ||
        data[0] is! int ||
        data[1] is! int ||
        data[2] is! String ||
        data[3] is! String) {
      return null;
    }
    try {
      return HighlightMark(data[0], data[1], data[2], title: data[3]);
    } on FormatException {
      return null;
    }
  }
}

class Moment extends Span {
  Moment(super.start, super.end, this.marks);
  final List<HighlightMark> marks;
  String get label =>
      marks.map((m) => m.title).where((v) => v.isNotEmpty).firstOrNull ??
      'Highlight';
  String get authors => marks.map((m) => m.author).toSet().join(', ');
  String get id => '$start-$end';
}

List<Moment> mergeMarks(Iterable<HighlightMark> marks) {
  final sorted = {for (final m in marks) m.id: m}.values.toList()
    ..sort(
      (a, b) => a.start.compareTo(b.start) != 0
          ? a.start.compareTo(b.start)
          : a.id.compareTo(b.id),
    );
  final result = <Moment>[];
  for (final m in sorted) {
    if (result.isEmpty || result.last.end <= m.start) {
      result.add(Moment(m.start, m.end, [m]));
    } else {
      final prior = result.removeLast();
      result.add(
        Moment(
          prior.start,
          prior.end > m.end ? prior.end : m.end,
          prior.marks..add(m),
        ),
      );
    }
  }
  return result;
}

List<HighlightMark> readMarks(Object? payload) {
  if (payload is! Map || payload['version'] != 1) return [];
  final rows = payload['marks'];
  if (rows is! List || rows.length > 256) return [];
  return rows.map(HighlightMark.parse).whereType<HighlightMark>().toList();
}

Map<String, String> galleryDays(
  Map<String, Span> recordings,
  String Function(DateTime) label,
) {
  final entries = recordings.entries.toList()
    ..sort((a, b) => a.value.start.compareTo(b.value.start));
  String day = '';
  int end = 0;
  final result = <String, String>{};
  for (final e in entries) {
    final start = e.value.start;
    if (day.isEmpty ||
        start > end + const Duration(minutes: 10).inMicroseconds) {
      day = label(e.value.utc);
    }
    if (e.value.end > end) end = e.value.end;
    result[e.key] = day;
  }
  return result;
}

/// Allow a little editing room on both sides of uncertain replays. Apply
/// it to every lane to preserve sync, without rewriting shared highlight marks.
List<Span> withReplayHandles(List<Span> clips, Iterable<Span> uncertain) {
  const extra = 15000000;
  final sources = uncertain.toList();
  return clips.map((clip) {
    final padded = Span(clip.start - extra, clip.end + extra);
    return sources.any((s) => padded.intersect(s) != null) ? padded : clip;
  }).toList();
}

/// Time ranges never represented by any camera are removed from all lanes.
List<Span> coveredRanges(Iterable<Span> moments, Iterable<Span> sources) {
  final spans = <Span>[];
  for (final moment in moments) {
    for (final source in sources) {
      final r = moment.intersect(source);
      if (r != null) spans.add(r);
    }
  }
  spans.sort((a, b) => a.start.compareTo(b.start));
  final result = <Span>[];
  for (final span in spans) {
    if (result.isEmpty || result.last.end < span.start) {
      result.add(span);
    } else if (span.end > result.last.end) {
      result.last = Span(result.last.start, span.end);
    }
  }
  return result;
}

class TimelineSlice {
  const TimelineSlice(this.source, this.offset, this.length);
  final int? source;
  final int offset, length;
}

/// Prefer the current healthy source, falling back to another only for a gap.
/// Used for camera lanes and for a single dialogue lane with redundant takes.
List<TimelineSlice> timelineSlices(List<Span> ranges, List<Span> inputs) {
  final result = <TimelineSlice>[];
  for (final r in ranges) {
    var cursor = r.start;
    while (cursor < r.end) {
      int? chosen;
      var next = r.end;
      for (var i = 0; i < inputs.length; i++) {
        final s = inputs[i];
        if (s.start <= cursor && cursor < s.end) {
          chosen = i;
          if (s.end < next) next = s.end;
          break;
        }
        if (s.start > cursor && s.start < next) next = s.start;
      }
      result.add(
        TimelineSlice(
          chosen,
          chosen == null ? 0 : cursor - inputs[chosen].start,
          next - cursor,
        ),
      );
      cursor = next;
    }
  }
  return result;
}

/// One playable section. An author can have several distinct recording sessions.
class MomentSource extends Span {
  MomentSource(
    super.start,
    super.end,
    this.lane,
    this.name,
    this.path,
    this.recording,
  );
  final String lane, name, path, recording;
}

List<Map<String, Object>> momentOutputs(
  List<MomentSource> sources,
  List<Span> selection, {
  required bool independent,
  required bool full,
}) {
  final groups = <String, List<MomentSource>>{};
  for (final part in sources) {
    (groups[independent ? part.recording : part.lane] ??= []).add(part);
  }
  for (final parts in groups.values) {
    parts.sort((a, b) => a.start.compareTo(b.start));
  }
  final result = <Map<String, Object>>[];
  void add(List<MomentSource> parts, List<Span> ranges, String prefix) {
    if (ranges.isEmpty) return;
    final slices = timelineSlices(ranges, parts);
    if (!slices.any((s) => s.source != null)) return;
    result.add({
      'name': '$prefix${parts.first.name}',
      'slices': [
        for (final s in slices)
          {
            'path': s.source == null ? null : parts[s.source!].path,
            'offsetUs': s.offset,
            'durationUs': s.length,
          },
      ],
    });
  }

  if (!independent) {
    final ranges = coveredRanges(selection, sources);
    for (final parts in groups.values) {
      add(parts, ranges, '');
    }
  } else if (full) {
    for (final parts in groups.values) {
      add(parts, coveredRanges(selection, parts), '');
    }
  } else {
    final ordered = [...selection]..sort((a, b) => a.start.compareTo(b.start));
    for (var i = 0; i < ordered.length; i++) {
      final before = result.length;
      for (final parts in groups.values) {
        add(parts, coveredRanges([ordered[i]], parts), 'Clip ${i + 1} ');
      }
      if (before == result.length) {
        throw StateError(
          'No footage is available for clip ${i + 1}. Refresh the Gallery and try again.',
        );
      }
    }
  }
  if (result.isEmpty) {
    throw StateError('No footage is available for these times.');
  }
  return result;
}
