/// Keeps the saved mixer and loop settings in step with the score they belong to.
library;

import 'repeat_plan.dart';

/// Loop bounds inside a play order of [length] bars. The loop is switched off
/// when either end fell outside it.
({bool loop, int from, int to}) fitLoop(bool loop, int from, int to, int length) {
  if (length <= 0) return (loop: false, from: 0, to: 0);
  final inside = from < length && to < length;
  final start = from.clamp(0, length - 1);
  return (loop: loop && inside, from: start, to: to.clamp(start, length - 1));
}

/// The saved `mobile_playback` made to fit [score]: settings of parts that no
/// longer exist are dropped and the loop stays inside the play order.
Map<String, dynamic> fitPlayback(Map saved, Map<String, dynamic> score) {
  // Mixer ids: both piano staves play as one part.
  final parts = <String>{for (final s in (score['staves'] as List).cast<Map>())
    s['role'] == 'piano_rh' || s['role'] == 'piano_lh' ? 'piano' : '${s['id']}'};
  final out = <String, dynamic>{...saved.cast<String, dynamic>()};
  for (final key in ['volumes', 'instruments']) {
    final map = out[key];
    if (map is Map) out[key] = <String, dynamic>{for (final e in map.entries) if (parts.contains('${e.key}')) '${e.key}': e.value};
  }
  for (final key in ['muted', 'solo']) {
    final list = out[key];
    if (list is List) out[key] = [for (final id in list) if (parts.contains(id)) id];
  }
  if (out['focus'] is String && !parts.contains(out['focus'])) {
    out['focus'] = null;
    // Emphasis turned everyone else down for the part that is gone.
    if (out['focusMode'] != 'minus') out['volumes'] = <String, dynamic>{};
  }
  if (['loop', 'loopFrom', 'loopTo'].any(out.containsKey)) {
    int bar(Object? v) => v is int && v > 0 ? v : 0;
    final fit = fitLoop(out['loop'] == true, bar(out['loopFrom']), bar(out['loopTo']), RepeatPlanner().build(score).order.length);
    out['loop'] = fit.loop; out['loopFrom'] = fit.from; out['loopTo'] = fit.to;
  }
  return out;
}
