import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../account/account_session.dart';
import '../../database/activity_replay.dart';
import '../../database/replay_cipher.dart' show ReplayCipher;

const _maxPacket = 5 * 1024 * 1024 + 28;
const _header = 29; // replay cipher envelope around one JSON digit

enum _Op { hello, ready, snapshot, receipt, end, complete }

typedef LinkCounts = ({int sent, int received});

InternetAddress _privateAddress(String host) {
  final ip = InternetAddress.tryParse(host);
  if (ip != null && ip.type == InternetAddressType.IPv4 && ip.address == host) {
    final a = ip.rawAddress[0], b = ip.rawAddress[1];
    if (host == '127.0.0.1' ||
        a == 10 ||
        (a == 192 && b == 168) ||
        (a == 172 && b >= 16 && b <= 31)) {
      return ip;
    }
  }
  throw const FormatException('Expected private IPv4 address');
}

class _Reader {
  final StreamIterator<Uint8List> _stream;
  Uint8List _rest = Uint8List(0);
  _Reader(Socket socket) : _stream = StreamIterator(socket);

  Future<Uint8List> read(int size) async {
    final bytes = Uint8List(size);
    for (int at = 0; at < size;) {
      if (_rest.isEmpty) {
        if (!await _stream.moveNext()) throw StateError('Peer disconnected');
        _rest = _stream.current;
      }
      final used = min(size - at, _rest.length);
      bytes.setRange(at, at + used, _rest);
      at += used;
      _rest = Uint8List.sublistView(_rest, used);
    }
    return bytes;
  }
}

/// Explicit one-shot connection. No DNS, discovery, automatic upload or retry.
class PhoneTransport {
  final ActivityReplay replay;
  final AccountSession _owner;
  final ReplayDevice _local;
  final ReplayDevice _peer;
  Socket? _socket;
  bool _closed = false;
  bool _active = false;

  PhoneTransport(this.replay, this._owner, this._local, this._peer);

  void close() {
    _closed = true;
    _socket?.destroy();
  }

  void _check() {
    _owner.requireCurrent();
    if (_closed) throw StateError('Closed session');
  }

  Future<LinkCounts> sync(String host, int port) async {
    _check();
    final ip = _privateAddress(host);
    if (port < 1 || port > 65535) throw ArgumentError('Invalid port');
    if (_active) throw StateError('Sync already active');
    _active = true;
    Timer? deadline;
    try {
      await replay.checkpoint();
      _check();
      final socket = await Socket.connect(
        ip,
        port,
        timeout: const Duration(seconds: 10),
      );
      _socket = socket;
      _check();
      deadline = Timer(const Duration(seconds: 90), socket.destroy);
      return await _exchange(socket);
    } finally {
      deadline?.cancel();
      _socket?.destroy();
      _socket = null;
      _active = false;
    }
  }

  Future<LinkCounts> _exchange(Socket socket) async {
    final reader = _Reader(socket);
    final cipher = ReplayCipher(_owner.uid, [_local, _peer]);
    final server = await reader.read(32);
    final random = Random.secure();
    final client = Uint8List.fromList(
      List.generate(32, (_) => random.nextInt(256)),
    );
    String hex(Uint8List v) =>
        v.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final session = [hex(server), hex(client)];
    var sequence = 0;
    List<Object> context(Uint8List bytes) => [
      ...session,
      sequence++,
      sha256.convert(bytes).toString(),
    ];
    _check();
    socket.add(client);

    Future<void> send(_Op op, [Uint8List? packet]) async {
      final body = packet ?? Uint8List(0);
      final header = await cipher.seal(
        _peer,
        op.index,
        'link-v1',
        _local,
        _peer,
        context(body),
      );
      _check();
      socket.add((ByteData(4)..setUint32(0, body.length)).buffer.asUint8List());
      socket.add(header);
      if (body.isNotEmpty) socket.add(body);
      await socket.flush();
    }

    Future<(_Op, Uint8List)> receive(int limit, List<_Op> allowed) async {
      final n = ByteData.sublistView(await reader.read(4)).getUint32(0);
      if (n > limit) throw const FormatException('Packet too large');
      final header = await reader.read(_header);
      final body = await reader.read(n);
      _check();
      final code = await cipher.open(
        _peer,
        header,
        'link-v1',
        _peer,
        _local,
        context(body),
      );
      _check();
      if (code is! int ||
          !allowed.any((op) => op.index == code) ||
          (code == _Op.end.index && n != 0)) {
        throw const FormatException('Unexpected command');
      }
      return (_Op.values[code], body);
    }

    await send(_Op.hello);
    await receive(0, [_Op.ready]);
    final sent = await replay.flush(_peer.deviceId, (packet) async {
      await send(_Op.snapshot, packet);
      final (_, body) = await receive(128, [_Op.receipt]);
      return body.isEmpty ? null : body;
    });
    await send(_Op.end);
    int received = 0;
    for (int i = 0; ; i++) {
      final (op, body) = await receive(i < 7 ? _maxPacket : 0, [
        _Op.snapshot,
        _Op.end,
      ]);
      if (op == _Op.end) break;
      final receipt = await replay.receive(_peer.deviceId, body);
      if (receipt != null) received++;
      await send(_Op.receipt, receipt);
    }
    await send(_Op.complete);
    return (sent: sent, received: received);
  }
}
