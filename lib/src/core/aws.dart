import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// AWS access keys for Signature Version 4.
class AwsCredentials {
  const AwsCredentials({required this.accessKeyId, required this.secretAccessKey, this.sessionToken});

  /// Reads `ACCESS_KEY_ID:SECRET_ACCESS_KEY` or
  /// `ACCESS_KEY_ID:SECRET_ACCESS_KEY:SESSION_TOKEN`; null for anything else.
  static AwsCredentials? tryParse(String key) {
    final parts = key.trim().split(':');
    if (parts.length < 2 || parts.length > 3 || !RegExp(r'^(AKIA|ASIA)[A-Z0-9]{12,}$').hasMatch(parts[0])) return null;
    return AwsCredentials(accessKeyId: parts[0], secretAccessKey: parts[1], sessionToken: parts.length == 3 ? parts[2] : null);
  }

  final String accessKeyId;
  final String secretAccessKey;
  final String? sessionToken;
}

/// Signs a request with AWS Signature Version 4 and returns the headers to
/// add (`Authorization`, `X-Amz-Date`, and the session token if any).
Map<String, String> sigV4Headers({
  required String method,
  required Uri url,
  required Map<String, String> headers,
  required List<int> body,
  required AwsCredentials credentials,
  required String region,
  required String service,
  DateTime? now,
}) {
  final t = (now ?? DateTime.now()).toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  final date = '${t.year}${two(t.month)}${two(t.day)}';
  final stamp = '${date}T${two(t.hour)}${two(t.minute)}${two(t.second)}Z';

  final signed = <String, String>{
    for (final e in headers.entries) e.key.toLowerCase(): e.value.trim(),
    'host': url.hasPort && url.port != 443 && url.port != 80 ? '${url.host}:${url.port}' : url.host,
    'x-amz-date': stamp,
    if (credentials.sessionToken != null) 'x-amz-security-token': credentials.sessionToken!,
  };
  final names = signed.keys.toList()..sort();
  // Each path segment is encoded twice, as every AWS service but S3 wants.
  final path = url.pathSegments.isEmpty ? '/' : '/${url.pathSegments.map((s) => awsEncode(awsEncode(s))).join('/')}';
  final query = (url.queryParametersAll.entries.expand((e) => e.value.map((v) => '${awsEncode(e.key)}=${awsEncode(v)}')).toList()..sort())
      .join('&');
  final canonical = [
    method.toUpperCase(),
    path,
    query,
    ...names.map((n) => '$n:${signed[n]}'),
    '',
    names.join(';'),
    sha256.convert(body).toString(),
  ].join('\n');
  final scope = '$date/$region/$service/aws4_request';
  final toSign = ['AWS4-HMAC-SHA256', stamp, scope, sha256.convert(utf8.encode(canonical)).toString()].join('\n');
  List<int> hmac(List<int> key, String data) => Hmac(sha256, key).convert(utf8.encode(data)).bytes;
  var k = hmac(utf8.encode('AWS4${credentials.secretAccessKey}'), date);
  k = hmac(k, region);
  k = hmac(k, service);
  k = hmac(k, 'aws4_request');
  final signature = Hmac(sha256, k).convert(utf8.encode(toSign)).toString();
  return {
    'Authorization': 'AWS4-HMAC-SHA256 Credential=${credentials.accessKeyId}/$scope, SignedHeaders=${names.join(';')}, Signature=$signature',
    'X-Amz-Date': stamp,
    if (credentials.sessionToken != null) 'X-Amz-Security-Token': credentials.sessionToken!,
  };
}

/// Percent-encodes everything but `A-Z a-z 0-9 - _ . ~`, as AWS requires.
String awsEncode(String s) {
  final out = StringBuffer();
  for (final b in utf8.encode(s)) {
    final c = String.fromCharCode(b);
    if (RegExp(r'[A-Za-z0-9\-_.~]').hasMatch(c)) {
      out.write(c);
    } else {
      out.write('%${b.toRadixString(16).toUpperCase().padLeft(2, '0')}');
    }
  }
  return out.toString();
}

/// One message of AWS's binary event stream (`application/vnd.amazon.eventstream`).
class AwsEvent {
  const AwsEvent(this.headers, this.payload);
  final Map<String, Object> headers;
  final Uint8List payload;

  /// `:event-type`, e.g. `contentBlockDelta`.
  String? get eventType => headers[':event-type'] as String?;

  /// `event`, `exception` or `error`.
  String? get messageType => headers[':message-type'] as String?;
  String? get exceptionType => (headers[':exception-type'] ?? headers[':error-code']) as String?;

  Map<String, dynamic> get json {
    if (payload.isEmpty) return const {};
    final v = jsonDecode(utf8.decode(payload));
    return v is Map<String, dynamic> ? v : {'value': v};
  }
}

/// Splits raw bytes into [AwsEvent]s, across chunk boundaries.
Stream<AwsEvent> awsEventStream(Stream<List<int>> bytes) async* {
  var buf = BytesBuilder(copy: false);
  var pending = Uint8List(0);
  await for (final chunk in bytes) {
    buf.add(pending);
    buf.add(chunk);
    var data = buf.takeBytes();
    var offset = 0;
    while (data.length - offset >= 12) {
      final view = ByteData.sublistView(data, offset);
      final total = view.getUint32(0);
      final headersLength = view.getUint32(4);
      if (total < 16 || data.length - offset < total) break;
      final headers = _awsHeaders(Uint8List.sublistView(data, offset + 12, offset + 12 + headersLength));
      final payload = Uint8List.fromList(Uint8List.sublistView(data, offset + 12 + headersLength, offset + total - 4));
      yield AwsEvent(headers, payload);
      offset += total;
    }
    pending = Uint8List.fromList(Uint8List.sublistView(data, offset));
    buf = BytesBuilder(copy: false);
  }
}

Map<String, Object> _awsHeaders(Uint8List b) {
  final out = <String, Object>{};
  final v = ByteData.sublistView(b);
  var i = 0;
  while (i < b.length) {
    final nameLength = b[i];
    final name = utf8.decode(b.sublist(i + 1, i + 1 + nameLength));
    i += 1 + nameLength;
    final type = b[i];
    i += 1;
    switch (type) {
      case 0:
        out[name] = true;
      case 1:
        out[name] = false;
      case 2:
        out[name] = v.getInt8(i);
        i += 1;
      case 3:
        out[name] = v.getInt16(i);
        i += 2;
      case 4:
        out[name] = v.getInt32(i);
        i += 4;
      case 5 || 8:
        out[name] = v.getInt64(i);
        i += 8;
      case 6 || 7:
        final n = v.getUint16(i);
        i += 2;
        final raw = b.sublist(i, i + n);
        out[name] = type == 7 ? utf8.decode(raw) : raw;
        i += n;
      case 9:
        out[name] = b.sublist(i, i + 16);
        i += 16;
      default:
        return out;
    }
  }
  return out;
}

/// Builds one event-stream message (for tests and fakes).
Uint8List encodeAwsEvent(Map<String, String> headers, List<int> payload) {
  final h = BytesBuilder();
  headers.forEach((k, value) {
    final name = utf8.encode(k);
    final val = utf8.encode(value);
    h
      ..addByte(name.length)
      ..add(name)
      ..addByte(7)
      ..add([val.length >> 8, val.length & 0xff])
      ..add(val);
  });
  final hb = h.toBytes();
  final total = 12 + hb.length + payload.length + 4;
  final out = ByteData(total);
  out.setUint32(0, total);
  out.setUint32(4, hb.length);
  final bytes = out.buffer.asUint8List();
  bytes.setRange(12, 12 + hb.length, hb);
  bytes.setRange(12 + hb.length, 12 + hb.length + payload.length, payload);
  return bytes;
}
