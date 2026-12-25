import 'dart:typed_data';

import 'package:universal_ble/universal_ble.dart';

/// One DirCon ("Wahoo Direct Connect") frame: GATT over TCP.
///
/// `version(1) msgId(1) seq(1) respCode(1) bodyLength(2, big endian) body`
class DirconMessage {
  DirconMessage({
    this.version = 1,
    required this.msgId,
    required this.seqNum,
    required this.respCode,
    this.body = const [],
  });

  static const headerLength = 6;

  final int version;
  final int msgId;
  final int seqNum;
  final int respCode;
  final List<int> body;

  Uint8List encode() => Uint8List.fromList([
    version,
    msgId,
    seqNum & 0xFF,
    respCode,
    (body.length >> 8) & 0xFF,
    body.length & 0xFF,
    ...body,
  ]);

  @override
  String toString() => 'DirconMessage(msg: $msgId, seq: $seqNum, resp: $respCode, ${body.length} bytes)';
}

/// Cuts a TCP byte stream back into frames, whatever way it was chunked.
class DirconFrameAccumulator {
  final List<int> _buffer = [];

  List<DirconMessage> addBytes(List<int> bytes) {
    _buffer.addAll(bytes);
    final messages = <DirconMessage>[];
    while (_buffer.length >= DirconMessage.headerLength) {
      final length = (_buffer[4] << 8) | _buffer[5];
      final end = DirconMessage.headerLength + length;
      if (_buffer.length < end) break;
      messages.add(
        DirconMessage(
          version: _buffer[0],
          msgId: _buffer[1],
          seqNum: _buffer[2],
          respCode: _buffer[3],
          body: _buffer.sublist(DirconMessage.headerLength, end),
        ),
      );
      _buffer.removeRange(0, end);
    }
    return messages;
  }
}

/// UUIDs and characteristic properties as DirCon puts them on the wire.
abstract final class DirconCodec {
  static const uuidLength = 16;

  static const propertyRead = 0x01;
  static const propertyWrite = 0x02;
  static const propertyNotify = 0x04;

  static String normalize(String uuid) => BleUuidParser.string(uuid).toLowerCase();

  static List<int> uuidToBytes(String uuid) {
    final hex = normalize(uuid).replaceAll('-', '');
    return [for (var i = 0; i < 32; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)];
  }

  static String uuidFromBytes(List<int> bytes, [int offset = 0]) {
    final hex = [
      for (final b in bytes.sublist(offset, offset + uuidLength)) b.toRadixString(16).padLeft(2, '0'),
    ].join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-'
        '${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  static int encodeProperties(List<CharacteristicProperty> properties) {
    var bits = 0;
    if (properties.contains(CharacteristicProperty.read)) bits |= propertyRead;
    if (properties.contains(CharacteristicProperty.write) ||
        properties.contains(CharacteristicProperty.writeWithoutResponse)) {
      bits |= propertyWrite;
    }
    if (properties.contains(CharacteristicProperty.notify) || properties.contains(CharacteristicProperty.indicate)) {
      bits |= propertyNotify;
    }
    return bits;
  }

  static List<CharacteristicProperty> decodeProperties(int bits) => [
    if (bits & propertyRead != 0) CharacteristicProperty.read,
    if (bits & propertyWrite != 0) CharacteristicProperty.write,
    if (bits & propertyNotify != 0) CharacteristicProperty.notify,
  ];
}
