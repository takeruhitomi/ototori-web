import 'dart:typed_data';

/// Width / height of PNG or JPEG bytes, read from the header without decoding
/// the image. Null when the header is missing or truncated.
double? imageAspectRatio(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  double? ratio(int width, int height) => width > 0 && height > 0 ? width / height : null;
  if (bytes.length >= 24 && bytes[0] == 137 && bytes[1] == 80 && bytes[2] == 78 && bytes[3] == 71) {
    return ratio(data.getUint32(16), data.getUint32(20));
  }
  if (bytes.length < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8) return null;
  // JPEG: walk the marker segments to the frame header (SOF0..SOF2).
  var i = 2;
  while (i + 4 <= bytes.length) {
    if (bytes[i] != 0xFF) return null;
    final marker = bytes[i + 1];
    if (marker == 0xFF) { i++; continue; } // fill byte
    if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) { i += 2; continue; } // no payload
    if (marker == 0xD9 || marker == 0xDA) return null;
    if (marker >= 0xC0 && marker <= 0xC2) {
      return i + 9 <= bytes.length ? ratio(data.getUint16(i + 7), data.getUint16(i + 5)) : null;
    }
    final length = data.getUint16(i + 2);
    if (length < 2) return null;
    i += 2 + length;
  }
  return null;
}
