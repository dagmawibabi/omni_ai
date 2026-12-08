import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// Opens a WebSocket with headers (not on the web).
WebSocketChannel openWebSocket(Uri url, {Map<String, String> headers = const {}, List<String>? protocols}) =>
    IOWebSocketChannel.connect(url, headers: headers, protocols: protocols);

const webSocketHeaders = true;
