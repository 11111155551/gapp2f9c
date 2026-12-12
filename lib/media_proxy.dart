import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 本地媒体代理：在 127.0.0.1 上提供 HLS 清单改造服务。
///
/// 用途：部分站点的 m3u8 清单本身是加密的（拉下来是 base64 密文），
/// 直接交给播放器只会报错。本服务在本地把清单拉取并解密，再把里面的
/// 相对路径改写成绝对地址后返回给播放器；分片与 key 仍由播放器直接
/// 向 CDN 请求，因此本服务只承担一个文本文件的流量。
///
/// 模块（JS）侧只需要拼：
///   http://127.0.0.1:18923/hls?u=<原始url>&k=<密钥>&m=<ecb|cbc>
class MediaProxy {
  static const int port = 18923;
  static HttpServer? _server;

  static bool get running => _server != null;

  static String lastError = '';

  static Future<void> start() async {
    if (_server != null) return;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        final server = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          port,
          shared: false,
        );
        _server = server;
        lastError = '';
        server.listen(
          (request) {
            _handle(request);
          },
          onError: (_) {},
          cancelOnError: false,
        );
        return;
      } catch (e) {
        lastError = e.toString();
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
    }
  }

  static Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final path = request.uri.path;
      if (request.method == 'GET' && (path == '/hls' || path == '/media')) {
        await _serve(request, response);
        return;
      }
      if (request.method == 'POST' && path == '/api') {
        await _handleApi(request, response);
        return;
      }
      if (request.method == 'GET' && path == '/ping') {
        response.headers.contentType = ContentType.text;
        response.write('ok 18923 v2');
      } else {
        response.statusCode = HttpStatus.notFound;
      }
    } catch (error) {
      try {
        response.statusCode = HttpStatus.badGateway;
        response.write(error.toString());
      } catch (_) {}
    }
    try {
      await response.close();
    } catch (_) {}
  }

  static Future<void> _serve(
    HttpRequest request,
    HttpResponse response,
  ) async {
    final query = request.uri.queryParameters;
    final target = (query['u'] ?? '').trim();
    if (target.isEmpty) {
      response.statusCode = HttpStatus.badRequest;
      response.write('missing u');
      await response.close();
      return;
    }
    final uri = Uri.tryParse(target);
    if (uri == null || !uri.hasScheme) {
      response.statusCode = HttpStatus.badRequest;
      response.write('bad u');
      await response.close();
      return;
    }

    final key = (query['k'] ?? '').trim();
    final mode = (query['m'] ?? 'ecb').toLowerCase();
    final body = await _fetch(uri);
    if (body == null) {
      response.statusCode = HttpStatus.badGateway;
      response.write('upstream failed');
      await response.close();
      return;
    }

    var text = utf8.decode(body, allowMalformed: true);
    if (!_isPlaylist(text)) {
      final plain = _decrypt(body, key, mode);
      if (plain != null && _isPlaylist(plain)) text = plain;
    }

    if (!_isPlaylist(text)) {
      // 不是清单（可能是分片、封面等），原样透传。
      response.headers.contentType = ContentType.binary;
      response.add(body);
      await response.close();
      return;
    }

    final rewritten = _absolutize(text, uri);
    response.headers.contentType = ContentType(
      'application',
      'vnd.apple.mpegurl',
      charset: 'utf-8',
    );
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.write(rewritten);
    await response.close();
  }

  /// 通用接口代理：模块把请求交给这里，由宿主完成发送、解密、解压，
  /// 再返回明文。部分站点的响应是 base64 + AES-CBC + gzip 三层包着的。
  static Future<void> _handleApi(
    HttpRequest request,
    HttpResponse response,
  ) async {
    final raw = await utf8.decoder.bind(request).join();
    Map<String, dynamic> spec;
    try {
      spec = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      response.statusCode = HttpStatus.badRequest;
      response.write('bad spec');
      await response.close();
      return;
    }
    final target = (spec['url'] ?? '').toString();
    final uri = Uri.tryParse(target);
    if (uri == null || !uri.hasScheme) {
      response.statusCode = HttpStatus.badRequest;
      response.write('bad url');
      await response.close();
      return;
    }
    final method = (spec['method'] ?? 'GET').toString().toUpperCase();
    final headers = <String, String>{};
    final rawHeaders = spec['headers'];
    if (rawHeaders is Map) {
      rawHeaders.forEach((k, v) => headers[k.toString()] = v.toString());
    }
    String? text;
    try {
      text = await _apiCall(
        uri,
        method,
        headers,
        spec['body']?.toString(),
        (spec['k'] ?? '').toString(),
        (spec['iv'] ?? '').toString(),
        (spec['m'] ?? 'cbc').toString().toLowerCase(),
      );
    } catch (_) {
      text = null;
    }
    if (text == null) {
      response.statusCode = HttpStatus.badGateway;
      response.write('upstream failed');
      await response.close();
      return;
    }
    response.headers.contentType = ContentType.json;
    response.write(text);
    await response.close();
  }

  static Future<String?> _apiCall(
    Uri uri,
    String method,
    Map<String, String> headers,
    String? payload,
    String key,
    String iv,
    String mode,
  ) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      final request = method == 'POST'
          ? await client.postUrl(uri)
          : await client.getUrl(uri);
      headers.forEach((k, v) {
        if (v.isNotEmpty) {
          try {
            request.headers.set(k, v);
          } catch (_) {}
        }
      });
      if (payload != null && payload.isNotEmpty) {
        final bytes = utf8.encode(payload);
        request.headers.contentLength = bytes.length;
        request.add(bytes);
      }
      final upstream = await request.close();
      final builder = BytesBuilder(copy: false);
      await for (final chunk in upstream) {
        builder.add(chunk);
      }
      if (upstream.statusCode >= 400) return null;
      final bytes = builder.takeBytes();
      final text = utf8.decode(bytes, allowMalformed: true);
      if (_looksJson(text)) return text;
      return _decryptBytes(bytes, key, iv, mode) ?? text;
    } finally {
      client.close(force: true);
    }
  }

  static bool _looksJson(String text) {
    final trimmed = text.trimLeft();
    return trimmed.startsWith('{') || trimmed.startsWith('[');
  }

  static String? _decryptBytes(
    List<int> body,
    String keyText,
    String ivText,
    String mode,
  ) {
    if (keyText.isEmpty) return null;
    var encoded = utf8.decode(body, allowMalformed: true).trim();
    if (encoded.length > 1 && encoded.startsWith('"') && encoded.endsWith('"')) {
      encoded = encoded.substring(1, encoded.length - 1);
    }
    encoded = encoded.replaceAll(RegExp(r'\s'), '');
    if (encoded.isEmpty) return null;
    List<int> cipher;
    try {
      cipher = base64.decode(base64.normalize(encoded));
    } catch (_) {
      return null;
    }
    if (cipher.isEmpty || cipher.length % 16 != 0) return null;
    final keyBytes = _keyBytes(keyText);
    if (keyBytes == null) return null;
    final ivBytes = _keyBytes(ivText) ?? Uint8List(16);
    final aes = _Aes128(keyBytes);
    final out = Uint8List(cipher.length);
    final block = Uint8List(16);
    final current = Uint8List(16);
    final previous = Uint8List(16)..setAll(0, ivBytes);
    for (var offset = 0; offset < cipher.length; offset += 16) {
      current.setRange(0, 16, cipher, offset);
      aes.decryptBlock(current, 0, block);
      if (mode == 'ecb') {
        out.setRange(offset, offset + 16, block);
      } else {
        for (var i = 0; i < 16; i++) {
          out[offset + i] = block[i] ^ previous[i];
        }
        previous.setAll(0, current);
      }
    }
    var bytes = out;
    final pad = bytes.isEmpty ? 0 : bytes[bytes.length - 1];
    if (pad > 0 && pad <= 16 && pad <= bytes.length) {
      var valid = true;
      for (var i = bytes.length - pad; i < bytes.length; i++) {
        if (bytes[i] != pad) {
          valid = false;
          break;
        }
      }
      if (valid) bytes = bytes.sublist(0, bytes.length - pad);
    }
    if (bytes.length > 4 &&
        bytes[0] == 0x48 &&
        bytes[1] == 0x34 &&
        bytes[2] == 0x73 &&
        bytes[3] == 0x49) {
      // 解出来的还是 base64 的 gzip
      try {
        final inner = base64.decode(base64.normalize(
          utf8.decode(bytes).replaceAll(RegExp(r'\s'), ''),
        ));
        bytes = Uint8List.fromList(gzip.decode(inner));
      } catch (_) {}
    } else if (bytes.length > 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) {
      try {
        bytes = Uint8List.fromList(gzip.decode(bytes));
      } catch (_) {}
    }
    final text = utf8.decode(bytes, allowMalformed: true);
    var end = text.length;
    while (end > 0 && text.codeUnitAt(end - 1) == 0) {
      end--;
    }
    return text.substring(0, end);
  }

  static Future<List<int>?> _fetch(Uri uri) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final request = await client.getUrl(uri);
      request.headers.set(
        HttpHeaders.userAgentHeader,
        'Dart/3.12 (dart:io)',
      );
      final upstream = await request.close();
      if (upstream.statusCode >= 400) return null;
      final builder = BytesBuilder(copy: false);
      await for (final chunk in upstream) {
        builder.add(chunk);
      }
      return builder.takeBytes();
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static bool _isPlaylist(String text) {
    final head = text.trimLeft();
    return head.startsWith('#EXTM3U') || head.startsWith('#EXT-X');
  }

  static String? _decrypt(List<int> body, String keyText, String mode) {
    final text = _decryptBytes(body, keyText, '', mode);
    if (text == null) return null;
    return _isPlaylist(text) ? text : null;
  }

  static List<int>? _keyBytes(String keyText) {
    final trimmed = keyText.trim();
    if (trimmed.length == 32 &&
        RegExp(r'^[0-9a-fA-F]+$').hasMatch(trimmed)) {
      final out = Uint8List(16);
      for (var i = 0; i < 16; i++) {
        out[i] = int.parse(trimmed.substring(i * 2, i * 2 + 2), radix: 16);
      }
      return out;
    }
    final bytes = utf8.encode(trimmed);
    if (bytes.length == 16) return bytes;
    if (bytes.length > 16) return bytes.sublist(0, 16);
    return null;
  }

  static String _absolutize(String text, Uri base) {
    final origin = '${base.scheme}://${base.authority}';
    var directory = base.path;
    final slash = directory.lastIndexOf('/');
    directory = slash >= 0 ? directory.substring(0, slash + 1) : '/';
    final directoryAbs = origin + directory;
    final lines = const LineSplitter().convert(text);
    final out = <String>[];
    for (final raw in lines) {
      final line = raw.trimRight();
      if (line.isEmpty) {
        out.add(line);
        continue;
      }
      if (line.startsWith('#EXT-X-KEY') || line.startsWith('#EXT-X-MAP')) {
        out.add(
          line.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (match) {
            final value = match.group(1) ?? '';
            if (value.startsWith('http')) return match.group(0) ?? line;
            final absolute =
                value.startsWith('/') ? origin + value : directoryAbs + value;
            return 'URI="$absolute"';
          }),
        );
        continue;
      }
      if (line.startsWith('#')) {
        out.add(line);
        continue;
      }
      if (line.startsWith('http')) {
        out.add(line);
        continue;
      }
      out.add(line.startsWith('/') ? origin + line : directoryAbs + line);
    }
    return out.join('\n');
  }
}

/// 最小可用的 AES-128 实现，仅需解密（ECB / CBC 单块）。
class _Aes128 {
  _Aes128(List<int> key) : _roundKeys = _expand(key);

  final Uint8List _roundKeys;

  static const List<int> _sbox = [
    0x63, 0x7c, 0x77, 0x7b, 0xf2, 0x6b, 0x6f, 0xc5, 0x30, 0x01, 0x67, 0x2b,
    0xfe, 0xd7, 0xab, 0x76, 0xca, 0x82, 0xc9, 0x7d, 0xfa, 0x59, 0x47, 0xf0,
    0xad, 0xd4, 0xa2, 0xaf, 0x9c, 0xa4, 0x72, 0xc0, 0xb7, 0xfd, 0x93, 0x26,
    0x36, 0x3f, 0xf7, 0xcc, 0x34, 0xa5, 0xe5, 0xf1, 0x71, 0xd8, 0x31, 0x15,
    0x04, 0xc7, 0x23, 0xc3, 0x18, 0x96, 0x05, 0x9a, 0x07, 0x12, 0x80, 0xe2,
    0xeb, 0x27, 0xb2, 0x75, 0x09, 0x83, 0x2c, 0x1a, 0x1b, 0x6e, 0x5a, 0xa0,
    0x52, 0x3b, 0xd6, 0xb3, 0x29, 0xe3, 0x2f, 0x84, 0x53, 0xd1, 0x00, 0xed,
    0x20, 0xfc, 0xb1, 0x5b, 0x6a, 0xcb, 0xbe, 0x39, 0x4a, 0x4c, 0x58, 0xcf,
    0xd0, 0xef, 0xaa, 0xfb, 0x43, 0x4d, 0x33, 0x85, 0x45, 0xf9, 0x02, 0x7f,
    0x50, 0x3c, 0x9f, 0xa8, 0x51, 0xa3, 0x40, 0x8f, 0x92, 0x9d, 0x38, 0xf5,
    0xbc, 0xb6, 0xda, 0x21, 0x10, 0xff, 0xf3, 0xd2, 0xcd, 0x0c, 0x13, 0xec,
    0x5f, 0x97, 0x44, 0x17, 0xc4, 0xa7, 0x7e, 0x3d, 0x64, 0x5d, 0x19, 0x73,
    0x60, 0x81, 0x4f, 0xdc, 0x22, 0x2a, 0x90, 0x88, 0x46, 0xee, 0xb8, 0x14,
    0xde, 0x5e, 0x0b, 0xdb, 0xe0, 0x32, 0x3a, 0x0a, 0x49, 0x06, 0x24, 0x5c,
    0xc2, 0xd3, 0xac, 0x62, 0x91, 0x95, 0xe4, 0x79, 0xe7, 0xc8, 0x37, 0x6d,
    0x8d, 0xd5, 0x4e, 0xa9, 0x6c, 0x56, 0xf4, 0xea, 0x65, 0x7a, 0xae, 0x08,
    0xba, 0x78, 0x25, 0x2e, 0x1c, 0xa6, 0xb4, 0xc6, 0xe8, 0xdd, 0x74, 0x1f,
    0x4b, 0xbd, 0x8b, 0x8a, 0x70, 0x3e, 0xb5, 0x66, 0x48, 0x03, 0xf6, 0x0e,
    0x61, 0x35, 0x57, 0xb9, 0x86, 0xc1, 0x1d, 0x9e, 0xe1, 0xf8, 0x98, 0x11,
    0x69, 0xd9, 0x8e, 0x94, 0x9b, 0x1e, 0x87, 0xe9, 0xce, 0x55, 0x28, 0xdf,
    0x8c, 0xa1, 0x89, 0x0d, 0xbf, 0xe6, 0x42, 0x68, 0x41, 0x99, 0x2d, 0x0f,
    0xb0, 0x54, 0xbb, 0x16,
  ];

  static const List<int> _invSbox = [
    0x52, 0x09, 0x6a, 0xd5, 0x30, 0x36, 0xa5, 0x38, 0xbf, 0x40, 0xa3, 0x9e,
    0x81, 0xf3, 0xd7, 0xfb, 0x7c, 0xe3, 0x39, 0x82, 0x9b, 0x2f, 0xff, 0x87,
    0x34, 0x8e, 0x43, 0x44, 0xc4, 0xde, 0xe9, 0xcb, 0x54, 0x7b, 0x94, 0x32,
    0xa6, 0xc2, 0x23, 0x3d, 0xee, 0x4c, 0x95, 0x0b, 0x42, 0xfa, 0xc3, 0x4e,
    0x08, 0x2e, 0xa1, 0x66, 0x28, 0xd9, 0x24, 0xb2, 0x76, 0x5b, 0xa2, 0x49,
    0x6d, 0x8b, 0xd1, 0x25, 0x72, 0xf8, 0xf6, 0x64, 0x86, 0x68, 0x98, 0x16,
    0xd4, 0xa4, 0x5c, 0xcc, 0x5d, 0x65, 0xb6, 0x92, 0x6c, 0x70, 0x48, 0x50,
    0xfd, 0xed, 0xb9, 0xda, 0x5e, 0x15, 0x46, 0x57, 0xa7, 0x8d, 0x9d, 0x84,
    0x90, 0xd8, 0xab, 0x00, 0x8c, 0xbc, 0xd3, 0x0a, 0xf7, 0xe4, 0x58, 0x05,
    0xb8, 0xb3, 0x45, 0x06, 0xd0, 0x2c, 0x1e, 0x8f, 0xca, 0x3f, 0x0f, 0x02,
    0xc1, 0xaf, 0xbd, 0x03, 0x01, 0x13, 0x8a, 0x6b, 0x3a, 0x91, 0x11, 0x41,
    0x4f, 0x67, 0xdc, 0xea, 0x97, 0xf2, 0xcf, 0xce, 0xf0, 0xb4, 0xe6, 0x73,
    0x96, 0xac, 0x74, 0x22, 0xe7, 0xad, 0x35, 0x85, 0xe2, 0xf9, 0x37, 0xe8,
    0x1c, 0x75, 0xdf, 0x6e, 0x47, 0xf1, 0x1a, 0x71, 0x1d, 0x29, 0xc5, 0x89,
    0x6f, 0xb7, 0x62, 0x0e, 0xaa, 0x18, 0xbe, 0x1b, 0xfc, 0x56, 0x3e, 0x4b,
    0xc6, 0xd2, 0x79, 0x20, 0x9a, 0xdb, 0xc0, 0xfe, 0x78, 0xcd, 0x5a, 0xf4,
    0x1f, 0xdd, 0xa8, 0x33, 0x88, 0x07, 0xc7, 0x31, 0xb1, 0x12, 0x10, 0x59,
    0x27, 0x80, 0xec, 0x5f, 0x60, 0x51, 0x7f, 0xa9, 0x19, 0xb5, 0x4a, 0x0d,
    0x2d, 0xe5, 0x7a, 0x9f, 0x93, 0xc9, 0x9c, 0xef, 0xa0, 0xe0, 0x3b, 0x4d,
    0xae, 0x2a, 0xf5, 0xb0, 0xc8, 0xeb, 0xbb, 0x3c, 0x83, 0x53, 0x99, 0x61,
    0x17, 0x2b, 0x04, 0x7e, 0xba, 0x77, 0xd6, 0x26, 0xe1, 0x69, 0x14, 0x63,
    0x55, 0x21, 0x0c, 0x7d,
  ];

  static final Uint8List _mul9 = _buildMul(9);
  static final Uint8List _mul11 = _buildMul(11);
  static final Uint8List _mul13 = _buildMul(13);
  static final Uint8List _mul14 = _buildMul(14);

  static Uint8List _buildMul(int factor) {
    final table = Uint8List(256);
    for (var i = 0; i < 256; i++) {
      var a = i;
      var b = factor;
      var result = 0;
      while (b > 0) {
        if ((b & 1) != 0) result ^= a;
        final high = a & 0x80;
        a = (a << 1) & 0xff;
        if (high != 0) a ^= 0x1b;
        b >>= 1;
      }
      table[i] = result & 0xff;
    }
    return table;
  }

  static Uint8List _expand(List<int> key) {
    final roundKeys = Uint8List(176);
    roundKeys.setRange(0, 16, key);
    var rcon = 1;
    for (var i = 16; i < 176; i += 4) {
      var b0 = roundKeys[i - 4];
      var b1 = roundKeys[i - 3];
      var b2 = roundKeys[i - 2];
      var b3 = roundKeys[i - 1];
      if (i % 16 == 0) {
        final temp = b0;
        b0 = _sbox[b1] ^ rcon;
        b1 = _sbox[b2];
        b2 = _sbox[b3];
        b3 = _sbox[temp];
        rcon = (rcon << 1) ^ ((rcon & 0x80) != 0 ? 0x1b : 0);
        rcon &= 0xff;
      }
      roundKeys[i] = roundKeys[i - 16] ^ b0;
      roundKeys[i + 1] = roundKeys[i - 15] ^ b1;
      roundKeys[i + 2] = roundKeys[i - 14] ^ b2;
      roundKeys[i + 3] = roundKeys[i - 13] ^ b3;
    }
    return roundKeys;
  }

  void decryptBlock(List<int> input, int offset, Uint8List out) {
    final state = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      state[i] = input[offset + i] ^ _roundKeys[160 + i];
    }
    for (var round = 9; round >= 1; round--) {
      _invShiftRows(state);
      for (var i = 0; i < 16; i++) {
        state[i] = _invSbox[state[i]];
      }
      final base = round * 16;
      for (var i = 0; i < 16; i++) {
        state[i] ^= _roundKeys[base + i];
      }
      _invMixColumns(state);
    }
    _invShiftRows(state);
    for (var i = 0; i < 16; i++) {
      state[i] = _invSbox[state[i]];
    }
    for (var i = 0; i < 16; i++) {
      state[i] ^= _roundKeys[i];
    }
    out.setAll(0, state);
  }

  static void _invShiftRows(Uint8List s) {
    // 行 1 右移 1
    var t = s[13];
    s[13] = s[9];
    s[9] = s[5];
    s[5] = s[1];
    s[1] = t;
    // 行 2 右移 2
    t = s[2];
    s[2] = s[10];
    s[10] = t;
    t = s[6];
    s[6] = s[14];
    s[14] = t;
    // 行 3 右移 3（等价左移 1）
    t = s[3];
    s[3] = s[7];
    s[7] = s[11];
    s[11] = s[15];
    s[15] = t;
  }

  static void _invMixColumns(Uint8List s) {
    for (var c = 0; c < 16; c += 4) {
      final a0 = s[c];
      final a1 = s[c + 1];
      final a2 = s[c + 2];
      final a3 = s[c + 3];
      s[c] = _mul14[a0] ^ _mul11[a1] ^ _mul13[a2] ^ _mul9[a3];
      s[c + 1] = _mul9[a0] ^ _mul14[a1] ^ _mul11[a2] ^ _mul13[a3];
      s[c + 2] = _mul13[a0] ^ _mul9[a1] ^ _mul14[a2] ^ _mul11[a3];
      s[c + 3] = _mul11[a0] ^ _mul13[a1] ^ _mul9[a2] ^ _mul14[a3];
    }
  }
}