# tonal chord detection

`lib/chord_detect.dart` is a Dart port of `@tonaljs/chord-detect` and the
chord dictionary of `@tonaljs/chord-type` from tonal by danigb and
contributors, distributed under the MIT License (reproduced in `LICENSE`).
Upstream: https://github.com/tonaljs/tonal, ported from commit
6509ff251a3f146c41e2615f46536d0157e869b7 (2026-11-25).

The port keeps tonal's detection rules, ranking and chord symbols. It adds
`chordForPitchClasses`, which spells timeline pitch classes and returns the
best name for the practice view. `test/chord_detect_test.dart` carries the
cases of tonal's `packages/chord-detect/test.ts` and README.
