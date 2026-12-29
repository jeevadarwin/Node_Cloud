import 'dart:convert';
import 'dart:typed_data';

/// Pure-Dart AES-256-GCM (NIST SP 800-38D / FIPS-197) decryptor for Node Cloud
/// encrypted route sync pointers. Zero external or GPL dependencies.
class SyncCrypto {
  static const List<int> _sbox = [
    0x63, 0x7c, 0x77, 0x7b, 0xf2, 0x6b, 0x6f, 0xc5, 0x30, 0x01, 0x67, 0x2b, 0xfe, 0xd7, 0xab, 0x76,
    0xca, 0x82, 0xc9, 0x7d, 0xfa, 0x59, 0x47, 0xf0, 0xad, 0xd4, 0xa2, 0xaf, 0x9c, 0xa4, 0x72, 0xc0,
    0xb7, 0xfd, 0x93, 0x26, 0x36, 0x3f, 0xf7, 0xcc, 0x34, 0xa5, 0xe5, 0xf1, 0x71, 0xd8, 0x31, 0x15,
    0x04, 0xc7, 0x23, 0xc3, 0x18, 0x96, 0x05, 0x9a, 0x07, 0x12, 0x80, 0xe2, 0xeb, 0x27, 0xb2, 0x75,
    0x09, 0x83, 0x2c, 0x1a, 0x1b, 0x6e, 0x5a, 0xa0, 0x52, 0x3b, 0xd6, 0xb3, 0x29, 0xe3, 0x2f, 0x84,
    0x53, 0xd1, 0x00, 0xed, 0x20, 0xfc, 0xb1, 0x5b, 0x6a, 0xcb, 0xbe, 0x39, 0x4a, 0x4c, 0x58, 0xcf,
    0xd0, 0xef, 0xaa, 0xfb, 0x43, 0x4d, 0x33, 0x85, 0x45, 0xf9, 0x02, 0x7f, 0x50, 0x3c, 0x9f, 0xa8,
    0x51, 0xa3, 0x40, 0x8f, 0x92, 0x9d, 0x38, 0xf5, 0xbc, 0xb6, 0xda, 0x21, 0x10, 0xff, 0xf3, 0xd2,
    0xcd, 0x0c, 0x13, 0xec, 0x5f, 0x97, 0x44, 0x17, 0xc4, 0xa7, 0x7e, 0x3d, 0x64, 0x5d, 0x19, 0x73,
    0x60, 0x81, 0x4f, 0xdc, 0x22, 0x2a, 0x90, 0x88, 0x46, 0xee, 0xb8, 0x14, 0xde, 0x5e, 0x0b, 0xdb,
    0xe0, 0x32, 0x3a, 0x0a, 0x49, 0x06, 0x24, 0x5c, 0xc2, 0xd3, 0xac, 0x62, 0x91, 0x95, 0xe4, 0x79,
    0xe7, 0xc8, 0x37, 0x6d, 0x8d, 0xd5, 0x4e, 0xa9, 0x6c, 0x56, 0xf4, 0xea, 0x65, 0x7a, 0xae, 0x08,
    0xba, 0x78, 0x25, 0x2e, 0x1c, 0xa6, 0xb4, 0xc6, 0xe8, 0xdd, 0x74, 0x1f, 0x4b, 0xbd, 0x8b, 0x8a,
    0x70, 0x3e, 0xb5, 0x66, 0x48, 0x03, 0xf6, 0x0e, 0x61, 0x35, 0x57, 0xb9, 0x86, 0xc1, 0x1d, 0x9e,
    0xe1, 0xf8, 0x98, 0x11, 0x69, 0xd9, 0x8e, 0x94, 0x9b, 0x1e, 0x87, 0xe9, 0xce, 0x55, 0x28, 0xdf,
    0x8c, 0xa1, 0x89, 0x0d, 0xbf, 0xe6, 0x42, 0x68, 0x41, 0x99, 0x2d, 0x0f, 0xb0, 0x54, 0xbb, 0x16,
  ];

  static const List<int> _rcon = [
    0x00, 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36,
  ];

  static Uint8List decodeBase64Url(String raw) {
    var clean = raw.trim();
    final mod = clean.length % 4;
    if (mod != 0) {
      clean = clean.padRight(clean.length + (4 - mod), '=');
    }
    return base64Url.decode(clean);
  }

  static int _xtime(int x) {
    final hi = (x & 0x80) != 0;
    final res = (x << 1) & 0xff;
    return hi ? (res ^ 0x1b) : res;
  }

  static int _mul(int a, int b) {
    var res = 0;
    var x = a;
    var y = b;
    for (int i = 0; i < 8; i++) {
      if ((y & 1) != 0) res ^= x;
      x = _xtime(x);
      y >>= 1;
    }
    return res;
  }

  static Uint32List _expandKey256(Uint8List key) {
    if (key.length != 32) {
      throw ArgumentError('AES-256 key must be 32 bytes');
    }
    final w = Uint32List(60); // 4 * (14 + 1)
    for (int i = 0; i < 8; i++) {
      w[i] = (key[4 * i] << 24) |
          (key[4 * i + 1] << 16) |
          (key[4 * i + 2] << 8) |
          key[4 * i + 3];
    }
    for (int i = 8; i < 60; i++) {
      var temp = w[i - 1];
      if (i % 8 == 0) {
        temp = ((temp << 8) | ((temp >> 24) & 0xff)) & 0xffffffff;
        temp = (_sbox[(temp >> 24) & 0xff] << 24) |
            (_sbox[(temp >> 16) & 0xff] << 16) |
            (_sbox[(temp >> 8) & 0xff] << 8) |
            _sbox[temp & 0xff];
        temp ^= (_rcon[i ~/ 8] << 24);
      } else if (i % 8 == 4) {
        temp = (_sbox[(temp >> 24) & 0xff] << 24) |
            (_sbox[(temp >> 16) & 0xff] << 16) |
            (_sbox[(temp >> 8) & 0xff] << 8) |
            _sbox[temp & 0xff];
      }
      w[i] = (w[i - 8] ^ temp) & 0xffffffff;
    }
    return w;
  }

  static void _addRoundKey(Uint8List s, Uint32List w, int round) {
    final base = round * 4;
    for (int c = 0; c < 4; c++) {
      final word = w[base + c];
      s[4 * c] ^= (word >> 24) & 0xff;
      s[4 * c + 1] ^= (word >> 16) & 0xff;
      s[4 * c + 2] ^= (word >> 8) & 0xff;
      s[4 * c + 3] ^= word & 0xff;
    }
  }

  static void _subBytes(Uint8List s) {
    for (int i = 0; i < 16; i++) {
      s[i] = _sbox[s[i]];
    }
  }

  static void _shiftRows(Uint8List s) {
    // Row 1
    final t1 = s[1];
    s[1] = s[5];
    s[5] = s[9];
    s[9] = s[13];
    s[13] = t1;
    // Row 2
    final t2 = s[2];
    final t6 = s[6];
    s[2] = s[10];
    s[6] = s[14];
    s[10] = t2;
    s[14] = t6;
    // Row 3
    final t15 = s[15];
    s[15] = s[11];
    s[11] = s[7];
    s[7] = s[3];
    s[3] = t15;
  }

  static void _mixColumns(Uint8List s) {
    for (int c = 0; c < 4; c++) {
      final i = c * 4;
      final a0 = s[i];
      final a1 = s[i + 1];
      final a2 = s[i + 2];
      final a3 = s[i + 3];
      s[i] = _mul(a0, 2) ^ _mul(a1, 3) ^ a2 ^ a3;
      s[i + 1] = a0 ^ _mul(a1, 2) ^ _mul(a2, 3) ^ a3;
      s[i + 2] = a0 ^ a1 ^ _mul(a2, 2) ^ _mul(a3, 3);
      s[i + 3] = _mul(a0, 3) ^ a1 ^ a2 ^ _mul(a3, 2);
    }
  }

  static Uint8List _aesEncryptBlock(Uint8List block, Uint32List w) {
    final s = Uint8List.fromList(block);
    _addRoundKey(s, w, 0);
    for (int r = 1; r < 14; r++) {
      _subBytes(s);
      _shiftRows(s);
      _mixColumns(s);
      _addRoundKey(s, w, r);
    }
    _subBytes(s);
    _shiftRows(s);
    _addRoundKey(s, w, 14);
    return s;
  }

  static Uint8List _gfMul128(Uint8List x, Uint8List y) {
    final z = Uint8List(16);
    final v = Uint8List.fromList(y);
    for (int i = 0; i < 128; i++) {
      final bit = (x[i >> 3] >> (7 - (i & 7))) & 1;
      if (bit != 0) {
        for (int b = 0; b < 16; b++) {
          z[b] ^= v[b];
        }
      }
      final lsb = (v[15] & 1) != 0;
      for (int b = 15; b > 0; b--) {
        v[b] = ((v[b] >> 1) | ((v[b - 1] & 1) << 7)) & 0xff;
      }
      v[0] = (v[0] >> 1) & 0xff;
      if (lsb) {
        v[0] ^= 0xe1;
      }
    }
    return z;
  }

  static Uint8List _ghash(Uint8List h, Uint8List aad, Uint8List ciphertext) {
    var y = Uint8List(16);

    void absorb(Uint8List data) {
      for (int off = 0; off < data.length; off += 16) {
        final end = (off + 16 <= data.length) ? off + 16 : data.length;
        for (int i = 0; i < end - off; i++) {
          y[i] ^= data[off + i];
        }
        y = _gfMul128(y, h);
      }
    }

    absorb(aad);
    absorb(ciphertext);

    final lenBlock = Uint8List(16);
    final bd = ByteData.sublistView(lenBlock);
    bd.setUint64(0, aad.length * 8);
    bd.setUint64(8, ciphertext.length * 8);
    for (int i = 0; i < 16; i++) {
      y[i] ^= lenBlock[i];
    }
    return _gfMul128(y, h);
  }

  static void _incCounter32(Uint8List counterBlock) {
    for (int i = 15; i >= 12; i--) {
      final sum = (counterBlock[i] + 1) & 0xff;
      counterBlock[i] = sum;
      if (sum != 0) break;
    }
  }

  static Uint8List decryptAesGcm256({
    required Uint8List key,
    required Uint8List iv,
    required Uint8List ciphertextWithTag,
  }) {
    if (key.length != 32) {
      throw const FormatException('Invalid AES-256 key length');
    }
    if (iv.length != 12) {
      throw const FormatException('Expected 12-byte GCM IV');
    }
    if (ciphertextWithTag.length < 16) {
      throw const FormatException('Ciphertext too short for GCM tag');
    }

    final ctLen = ciphertextWithTag.length - 16;
    final ciphertext = Uint8List.sublistView(ciphertextWithTag, 0, ctLen);
    final expectedTag = Uint8List.sublistView(ciphertextWithTag, ctLen);

    final w = _expandKey256(key);
    final h = _aesEncryptBlock(Uint8List(16), w);

    final j0 = Uint8List(16);
    j0.setRange(0, 12, iv);
    j0[15] = 1;

    final sTagBlock = _aesEncryptBlock(j0, w);
    final ghashVal = _ghash(h, Uint8List(0), ciphertext);
    int diff = 0;
    for (int i = 0; i < 16; i++) {
      final actual = ghashVal[i] ^ sTagBlock[i];
      diff |= (actual ^ expectedTag[i]);
    }
    if (diff != 0) {
      throw const FormatException('AES-GCM authentication tag mismatch');
    }

    final counter = Uint8List.fromList(j0);
    final out = Uint8List(ctLen);
    for (int off = 0; off < ctLen; off += 16) {
      _incCounter32(counter);
      final stream = _aesEncryptBlock(counter, w);
      final end = (off + 16 <= ctLen) ? off + 16 : ctLen;
      for (int i = 0; i < end - off; i++) {
        out[off + i] = ciphertext[off + i] ^ stream[i];
      }
    }
    return out;
  }

  static Map<String, dynamic> decryptJsonEnvelope(
    Map<String, dynamic> envelope,
    String syncKeyB64,
  ) {
    if (envelope['v'] != 1) {
      throw const FormatException('Unsupported sync envelope version');
    }
    final key = decodeBase64Url(syncKeyB64);
    final iv = decodeBase64Url((envelope['iv'] as String? ?? ''));
    final ct = decodeBase64Url((envelope['ct'] as String? ?? ''));
    final plainBytes = decryptAesGcm256(
      key: key,
      iv: iv,
      ciphertextWithTag: ct,
    );
    final decoded = jsonDecode(utf8.decode(plainBytes));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Decrypted payload must be a JSON object');
    }
    return decoded;
  }
}
