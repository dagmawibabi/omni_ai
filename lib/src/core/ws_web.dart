import 'package:web_socket_channel/web_socket_channel.dart';

/// Opens a WebSocket. Browsers can't send headers on WebSockets, so
/// [headers] are dropped; providers pass keys another way.
WebSocketChannel openWebSocket(Uri url, {Map<String, String> headers = const {}, List<String>? protocols}) =>
    WebSocketChannel.connect(url, protocols: protocols);

const webSocketHeaders = false;
