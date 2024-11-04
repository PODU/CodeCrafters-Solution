import 'dart:typed_data';

/// SHA-1, written out by hand so the project needs no packages.
/// Dart ints are 64-bit here, so every step is masked back to 32 bits.
Uint8List sha1(List<int> data) {
  const mask = 0xFFFFFFFF;
  final length = data.length;
  // Message, then 0x80, then zeros, then the bit length in the last 8 bytes.
  final paddedLength = ((length + 8) ~/ 64 + 1) * 64;
  final message = Uint8List(paddedLength)..setRange(0, length, data);
  message[length] = 0x80;
  final view = ByteData.sublistView(message);
  final bitLength = length * 8;
  view.setUint32(paddedLength - 8, (bitLength >> 32) & mask);
  view.setUint32(paddedLength - 4, bitLength & mask);

  var h0 = 0x67452301;
  var h1 = 0xEFCDAB89;
  var h2 = 0x98BADCFE;
  var h3 = 0x10325476;
  var h4 = 0xC3D2E1F0;
  final w = Uint32List(80);

  for (var chunk = 0; chunk < paddedLength; chunk += 64) {
    for (var i = 0; i < 16; i++) {
      w[i] = view.getUint32(chunk + i * 4);
    }
    for (var i = 16; i < 80; i++) {
      w[i] = _rotateLeft(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }

    var a = h0, b = h1, c = h2, d = h3, e = h4;
    for (var i = 0; i < 80; i++) {
      int f, k;
      if (i < 20) {
        f = (b & c) | ((~b & mask) & d);
        k = 0x5A827999;
      } else if (i < 40) {
        f = b ^ c ^ d;
        k = 0x6ED9EBA1;
      } else if (i < 60) {
        f = (b & c) | (b & d) | (c & d);
        k = 0x8F1BBCDC;
      } else {
        f = b ^ c ^ d;
        k = 0xCA62C1D6;
      }
      final temp = (_rotateLeft(a, 5) + f + e + k + w[i]) & mask;
      e = d;
      d = c;
      c = _rotateLeft(b, 30);
      b = a;
      a = temp;
    }

    h0 = (h0 + a) & mask;
    h1 = (h1 + b) & mask;
    h2 = (h2 + c) & mask;
    h3 = (h3 + d) & mask;
    h4 = (h4 + e) & mask;
  }

  final digest = ByteData(20)
    ..setUint32(0, h0)
    ..setUint32(4, h1)
    ..setUint32(8, h2)
    ..setUint32(12, h3)
    ..setUint32(16, h4);
  return digest.buffer.asUint8List();
}

int _rotateLeft(int value, int bits) =>
    ((value << bits) | (value >> (32 - bits))) & 0xFFFFFFFF;
