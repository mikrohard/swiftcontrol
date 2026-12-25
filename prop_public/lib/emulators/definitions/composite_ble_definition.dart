import 'package:flutter/foundation.dart';
import 'package:prop/emulators/ble_definition.dart';
import 'package:prop/emulators/transporter/transporter.dart';
import 'package:universal_ble/universal_ble.dart';

/// Serves several [BleDefinition]s as one peripheral, routing every request to
/// the child that owns the service or characteristic.
class CompositeBleDefinition extends BleDefinition {
  CompositeBleDefinition({List<BleDefinition> initial = const []}) {
    _children.addAll(initial);
  }

  final List<BleDefinition> _children = [];

  /// Read-only view of the currently attached children, in attach-order.
  List<BleDefinition> get children => List.unmodifiable(_children);

  @override
  set transporter(Transporter? value) {
    super.transporter = value;
    for (final child in _children) {
      child.transporter = value;
    }
  }

  /// Attach [def] as a new child. Returns `true` if it was newly added.
  bool attach(BleDefinition def) {
    if (_children.contains(def)) return false;
    _children.add(def);
    def.transporter = transporter;
    return true;
  }

  /// Detach [def]. Returns `true` if [def] was a current child.
  bool detach(BleDefinition def) {
    if (!_children.remove(def)) return false;
    def.transporter = null;
    return true;
  }

  /// First child whose runtime type is [T], or `null` if none.
  T? firstOfType<T extends BleDefinition>() {
    for (final c in _children) {
      if (c is T) return c;
    }
    return null;
  }

  static String _normalize(String uuid) => BleUuidParser.string(uuid).toLowerCase();

  static List<String> _distinct(Iterable<String> uuids) {
    final seen = <String>{};
    return [
      for (final uuid in uuids)
        if (seen.add(_normalize(uuid))) uuid,
    ];
  }

  BleDefinition? _ownerOf(String characteristicUUID) {
    final wanted = _normalize(characteristicUUID);
    for (final child in _children) {
      for (final service in child.serviceUUIDs) {
        if (child.getCharacteristics(service).any((c) => c.uuid.toLowerCase() == wanted)) return child;
      }
    }
    return null;
  }

  @override
  List<String> get serviceUUIDs => _distinct(_children.expand((c) => c.serviceUUIDs));

  @override
  List<String> get advertiseServiceUUIDs => _distinct(_children.expand((c) => c.advertiseServiceUUIDs));

  /// The characteristics of the first child serving [serviceUUID]: a service
  /// can be on a peripheral only once.
  @override
  List<BleCharacteristic> getCharacteristics(String serviceUUID) {
    final wanted = _normalize(serviceUUID);
    for (final child in _children) {
      if (child.serviceUUIDs.any((s) => _normalize(s) == wanted)) return child.getCharacteristics(serviceUUID);
    }
    return const [];
  }

  @override
  void onWriteRequest(String characteristicUUID, List<int> characteristicData) =>
      _ownerOf(characteristicUUID)?.onWriteRequest(characteristicUUID, characteristicData);

  @override
  Future<Uint8List>? onReadRequest(String characteristicUUID) =>
      _ownerOf(characteristicUUID)?.onReadRequest(characteristicUUID);

  @override
  void onEnableNotificationRequest(String characteristicUUID) =>
      _ownerOf(characteristicUUID)?.onEnableNotificationRequest(characteristicUUID);

  /// Upstream frames belong to one trainer, so [DirconEmulator] hands them to
  /// that child directly.
  @override
  void onNotification(String characteristic, Uint8List bytes) {}
}
