import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:prop/dircon/dircon_framing.dart';
import 'package:prop/emulators/ble_definition.dart';
import 'package:prop/emulators/transporter/transporter.dart';
import 'package:prop/utils/constants.dart';
import 'package:prop/utils/shared.dart';
import 'package:universal_ble/universal_ble.dart';

/// Serves a [BleDefinition] to one DirCon client.
class NetworkTransporter extends Transporter {
  Socket? socket;
  NetworkTransporter({this.socket, required super.definition});

  final _frames = DirconFrameAccumulator();
  final _subscribed = <String>{};

  /// The client wrote without having subscribed to anything: OpenBikeControl
  /// apps do, and still wait for the answer.
  bool _answersUnasked = false;

  static String _normalize(String uuid) => DirconCodec.normalize(uuid);

  @override
  void sendCharacteristicNotification(String characteristicUUID, List<int> data, {int responseCode = 0}) {
    if (!_answersUnasked && !_subscribed.contains(_normalize(characteristicUUID))) return;
    _send(
      DirconMessage(
        msgId: FtmsMdnsConstants.DC_MESSAGE_CHARACTERISTIC_NOTIFICATION,
        seqNum: 0,
        respCode: 0,
        body: [...DirconCodec.uuidToBytes(characteristicUUID), ...data],
      ),
    );
  }

  void _send(DirconMessage message) {
    try {
      socket?.add(message.encode());
    } catch (e) {
      // The client went away between two frames; its socket's done event
      // cleans up.
      Logger.warn('DirCon: send failed: $e');
    }
  }

  void handleIncomingData(List<int> data) => _frames.addBytes(data).forEach(_handle);

  void _reply(DirconMessage request, List<int> body, {int code = 0}) => _send(
    DirconMessage(msgId: request.msgId, seqNum: request.seqNum, respCode: code, body: body),
  );

  BleCharacteristic? _characteristic(String uuid) {
    for (final service in definition.serviceUUIDs) {
      for (final c in definition.getCharacteristics(service)) {
        if (c.uuid.toLowerCase() == uuid) return c;
      }
    }
    return null;
  }

  void _handle(DirconMessage request) {
    if (request.msgId == FtmsMdnsConstants.DC_MESSAGE_DISCOVER_SERVICES) {
      return _reply(request, [for (final s in definition.serviceUUIDs) ...DirconCodec.uuidToBytes(s)]);
    }
    const uuidMessages = {
      FtmsMdnsConstants.DC_MESSAGE_DISCOVER_CHARACTERISTICS,
      FtmsMdnsConstants.DC_MESSAGE_READ_CHARACTERISTIC,
      FtmsMdnsConstants.DC_MESSAGE_WRITE_CHARACTERISTIC,
      FtmsMdnsConstants.DC_MESSAGE_ENABLE_CHARACTERISTIC_NOTIFICATIONS,
    };
    if (!uuidMessages.contains(request.msgId)) {
      return _reply(request, const [], code: FtmsMdnsConstants.DC_RC_UNKNOWN_MESSAGE_TYPE);
    }
    if (request.body.length < DirconCodec.uuidLength) {
      return _reply(request, const [], code: FtmsMdnsConstants.DC_RC_UNEXPECTED_ERROR);
    }
    final uuidBytes = request.body.sublist(0, DirconCodec.uuidLength);
    final uuid = DirconCodec.uuidFromBytes(uuidBytes);
    final payload = request.body.sublist(DirconCodec.uuidLength);

    if (request.msgId == FtmsMdnsConstants.DC_MESSAGE_DISCOVER_CHARACTERISTICS) {
      if (!definition.serviceUUIDs.any((s) => _normalize(s) == uuid)) {
        return _reply(request, uuidBytes, code: FtmsMdnsConstants.DC_RC_SERVICE_NOT_FOUND);
      }
      return _reply(request, [
        ...uuidBytes,
        for (final c in definition.getCharacteristics(uuid)) ...[
          ...DirconCodec.uuidToBytes(c.uuid),
          DirconCodec.encodeProperties(c.properties),
        ],
      ]);
    }

    final characteristic = _characteristic(uuid);
    if (characteristic == null) {
      return _reply(request, uuidBytes, code: FtmsMdnsConstants.DC_RC_CHARACTERISTIC_NOT_FOUND);
    }
    final properties = DirconCodec.encodeProperties(characteristic.properties);
    bool refused(int property) {
      if (properties & property != 0) return false;
      _reply(request, uuidBytes, code: FtmsMdnsConstants.DC_RC_CHARACTERISTIC_OPERATION_NOT_SUPPORTED);
      return true;
    }

    switch (request.msgId) {
      case FtmsMdnsConstants.DC_MESSAGE_READ_CHARACTERISTIC:
        if (refused(DirconCodec.propertyRead)) return;
        unawaited(_read(request, uuid, uuidBytes));
      case FtmsMdnsConstants.DC_MESSAGE_WRITE_CHARACTERISTIC:
        if (refused(DirconCodec.propertyWrite)) return;
        // Answer the write first: what it triggers (an FTMS control point
        // response) is a notification of its own, and has to come after.
        _reply(request, uuidBytes);
        if (_subscribed.isEmpty) _answersUnasked = true;
        definition.onWriteRequest(characteristic.uuid, payload);
      case FtmsMdnsConstants.DC_MESSAGE_ENABLE_CHARACTERISTIC_NOTIFICATIONS:
        if (refused(DirconCodec.propertyNotify)) return;
        final enable = payload.isEmpty || payload.first != 0;
        _answersUnasked = false;
        enable ? _subscribed.add(uuid) : _subscribed.remove(uuid);
        _reply(request, uuidBytes);
        if (enable) definition.onEnableNotificationRequest(characteristic.uuid);
    }
  }

  Future<void> _read(DirconMessage request, String uuid, List<int> uuidBytes) async {
    try {
      final value = await definition.onReadRequest(uuid) ?? Uint8List(0);
      _reply(request, [...uuidBytes, ...value]);
    } catch (e) {
      Logger.warn('DirCon: reading $uuid failed: $e');
      _reply(request, uuidBytes, code: FtmsMdnsConstants.DC_RC_UNEXPECTED_ERROR);
    }
  }
}
