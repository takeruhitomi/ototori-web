/// Keeps pinches apart from edits: one finger edits, two only zoom.
library;

import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';

/// Counts the fingers on the whole screen. [multiTouch] turns on with the
/// second one and stays on until shortly after the last is lifted, since the
/// fingers of a pinch never leave together.
class TouchGuard extends ChangeNotifier {
  TouchGuard() { GestureBinding.instance.pointerRouter.addGlobalRoute(_track); }

  static const cooldown = Duration(milliseconds: 150);
  final _down = <int>{};
  Timer? _release;
  bool _multiTouch = false;
  bool get multiTouch => _multiTouch;

  /// Whether [event] may start an edit. Recognizers see a finger before the
  /// global route does, so [_down] may not hold this one yet.
  bool allows(PointerDownEvent event) => !_multiTouch && _down.every((p) => p == event.pointer);

  void _track(PointerEvent event) {
    if (event is PointerDownEvent) {
      _down.add(event.pointer);
      if (_down.length < 2) return;
      _release?.cancel(); _release = null;
      _set(true);
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      _down.remove(event.pointer);
      if (_down.isEmpty && _multiTouch) _release ??= Timer(cooldown, () { _release = null; _set(false); });
    }
  }

  void _set(bool value) {
    if (_multiTouch == value) return;
    _multiTouch = value;
    notifyListeners();
  }

  @override
  void dispose() {
    _release?.cancel();
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_track);
    super.dispose();
  }
}

/// A recognizer that takes a lone finger only, and gives it up to the pinch
/// when a second one lands before the gesture was recognized.
mixin SingleFinger on OneSequenceGestureRecognizer {
  TouchGuard get touch;

  void yieldToPinch() { if (touch.multiTouch) resolve(GestureDisposition.rejected); }

  @override
  bool isPointerAllowed(PointerEvent event) =>
    event is PointerDownEvent && touch.allows(event) && super.isPointerAllowed(event);

  @override
  void dispose() {
    touch.removeListener(yieldToPinch);
    super.dispose();
  }
}

class SingleFingerVerticalDrag extends VerticalDragGestureRecognizer with SingleFinger {
  SingleFingerVerticalDrag(this.touch) { touch.addListener(yieldToPinch); }
  @override
  final TouchGuard touch;
}

class SingleFingerHorizontalDrag extends HorizontalDragGestureRecognizer with SingleFinger {
  SingleFingerHorizontalDrag(this.touch) { touch.addListener(yieldToPinch); }
  @override
  final TouchGuard touch;
}
