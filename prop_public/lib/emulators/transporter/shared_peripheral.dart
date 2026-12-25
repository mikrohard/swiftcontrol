import 'package:flutter/foundation.dart';
import 'package:prop/utils/shared.dart';
import 'package:universal_ble/universal_ble.dart';

/// Shares the device's one Bluetooth peripheral between the roles that use it:
/// the trainer bridge and the app's own controller peripherals. There is a
/// single advertisement, a single GATT database and a single request handler,
/// so every role goes through here.
class SharedPeripheral {
  SharedPeripheral._();

  static String normalize(String uuid) => BleUuidParser.string(uuid).toLowerCase();

  // --- Requests, routed by characteristic -----------------------------------

  /// The last handler registered for a characteristic answers; removing it
  /// brings the one before it back.
  static final _readHandlers = <String, List<OnPeripheralReadRequest>>{};
  static final _writeHandlers = <String, List<OnPeripheralWriteRequest>>{};

  static void _installHandlers() {
    UniversalBlePeripheral.setReadRequestHandlers(
      (deviceId, characteristicId, offset, value) =>
          _readHandlers[normalize(characteristicId)]?.last(deviceId, characteristicId, offset, value),
    );
    UniversalBlePeripheral.setWriteRequestHandlers(
      (deviceId, characteristicId, offset, value) =>
          _writeHandlers[normalize(characteristicId)]?.last(deviceId, characteristicId, offset, value),
    );
  }

  static void setReadHandler(String characteristicId, OnPeripheralReadRequest handler) {
    _readHandlers.putIfAbsent(normalize(characteristicId), () => []).add(handler);
    _installHandlers();
  }

  static void setWriteHandler(String characteristicId, OnPeripheralWriteRequest handler) {
    _writeHandlers.putIfAbsent(normalize(characteristicId), () => []).add(handler);
    _installHandlers();
  }

  static void _remove<T>(Map<String, List<T>> handlers, String characteristicId, T handler) {
    final id = normalize(characteristicId);
    final registered = handlers[id]?..remove(handler);
    if (registered?.isEmpty ?? false) handlers.remove(id);
  }

  static void removeReadHandler(String characteristicId, OnPeripheralReadRequest handler) =>
      _remove(_readHandlers, characteristicId, handler);

  static void removeWriteHandler(String characteristicId, OnPeripheralWriteRequest handler) =>
      _remove(_writeHandlers, characteristicId, handler);

  // --- Services --------------------------------------------------------------

  static final _protected = <String>{};
  static final _sharedOwners = <String, Set<Object>>{};

  /// Keeps [serviceUuids] through [clearUnprotectedServices].
  static void protectServices(Iterable<String> serviceUuids) => _protected.addAll(serviceUuids.map(normalize));

  static void unprotectServices(Iterable<String> serviceUuids) => _protected.removeAll(serviceUuids.map(normalize));

  static bool isProtected(String serviceUuid) {
    final uuid = normalize(serviceUuid);
    return _protected.contains(uuid) || _sharedOwners.containsKey(uuid);
  }

  static Future<void> clearUnprotectedServices() async {
    for (final service in await UniversalBlePeripheral.getServices()) {
      if (!isProtected(service)) await UniversalBlePeripheral.removeService(service);
    }
  }

  /// Adds a service several roles need, once.
  static Future<void> addSharedService(Object owner, BlePeripheralService service) async {
    final owners = _sharedOwners.putIfAbsent(normalize(service.uuid), () => {});
    final first = owners.isEmpty;
    owners.add(owner);
    if (first || !(await UniversalBlePeripheral.getServices()).map(normalize).contains(normalize(service.uuid))) {
      await UniversalBlePeripheral.addService(service);
    }
  }

  /// Removes it with its last owner.
  static Future<void> removeSharedService(Object owner, String serviceUuid) async {
    final uuid = normalize(serviceUuid);
    final owners = _sharedOwners[uuid];
    if (owners == null || !owners.remove(owner) || owners.isNotEmpty) return;
    _sharedOwners.remove(uuid);
    await UniversalBlePeripheral.removeService(serviceUuid);
  }

  // --- The one advertisement -------------------------------------------------

  static final _roles = <String, _AdvertisingRole>{};

  /// The name the trainer bridge advertises under, while it does.
  static final localName = ValueNotifier<String?>(null);

  static void setAdvertisedServices(
    String role,
    Iterable<String> serviceUuids, {
    Future<void> Function()? readvertise,
    Future<void> Function()? ensureServices,
    String? localName,
  }) {
    _roles[role] = _AdvertisingRole(serviceUuids.toList(), readvertise, ensureServices, localName);
    _updateLocalName();
  }

  static void removeAdvertisedServices(String role) {
    _roles.remove(role);
    _updateLocalName();
  }

  static void _updateLocalName() =>
      localName.value = _roles.values.map((r) => r.localName).whereType<String>().firstOrNull;

  static Iterable<_AdvertisingRole> _others(String role) =>
      _roles.entries.where((e) => e.key != role).map((e) => e.value);

  static bool othersAdvertise(String role) => _others(role).isNotEmpty;

  /// The name [role] should advertise: a name another role insists on wins.
  static String advertisedLocalName(String role, String ownName) =>
      _others(role).map((r) => r.localName).whereType<String>().firstOrNull ?? ownName;

  /// [own] followed by what the other roles advertise.
  static List<String> advertisedServices(String role, Iterable<String> own) {
    final seen = <String>{};
    return [
      for (final uuid in own.followedBy(_others(role).expand((r) => r.services)))
        if (seen.add(normalize(uuid))) uuid,
    ];
  }

  static bool _isShort(String uuid) => normalize(uuid).endsWith('-0000-1000-8000-00805f9b34fb');

  /// How many bytes [services] take in an advertisement.
  static int advertisedServicesCost(List<String> services) {
    final short = services.where(_isShort).length;
    final long = services.length - short;
    return (short == 0 ? 0 : 2 + 2 * short) + (long == 0 ? 0 : 2 + 16 * long);
  }

  /// The services that fit a legacy advertisement (31 bytes, of which the
  /// primary packet spends 3 on flags), earlier ones first.
  static List<String> fitPacket(List<String> services, {bool inScanResponse = false}) {
    final room = inScanResponse ? 31 : 28;
    final fitting = <String>[];
    for (final service in services) {
      if (advertisedServicesCost([...fitting, service]) <= room) fitting.add(service);
    }
    return fitting;
  }

  /// Windows refuses to advertise a service it does not host.
  static Future<List<String>> hostedOnWindows(List<String> services) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return services;
    final hosted = (await UniversalBlePeripheral.getServices()).map(normalize).toSet();
    return services.where((s) => hosted.contains(normalize(s))).toList();
  }

  /// Lets the other roles put up the advertisement again after [role] took it
  /// down.
  static Future<void> readvertiseOthers(String role) async {
    for (final other in _others(role).toList()) {
      await other.readvertise?.call();
    }
  }

  /// Makes sure the other roles' services are hosted before they are advertised.
  static Future<void> ensureOthersHosted(String role) async {
    for (final other in _others(role).toList()) {
      await other.ensureServices?.call();
    }
  }

  // --- Advertising state -----------------------------------------------------

  static String? _lastAdvertiser;

  /// Notes that [role] is about to start the advertisement: its errors are
  /// [role]'s.
  static void willAdvertise(String role) => _lastAdvertiser = role;

  static bool bluetoothWentAway(PeripheralAdvertisingState state, String? error) {
    if (state != PeripheralAdvertisingState.error || error == null) return false;
    final text = error.toLowerCase();
    return text.contains('bluetooth') &&
        (text.contains('off') || text.contains('restarted') || text.contains('disabled'));
  }

  /// The advertising reports that concern [role]: everything while it was the
  /// last to advertise, and Bluetooth going away in any case.
  static Stream<BlePeripheralAdvertisingStateChanged> advertisingStateStream(String role) =>
      UniversalBlePeripheral.advertisingStateStream.where((e) {
        if (e.state == PeripheralAdvertisingState.error) Logger.warn('Bluetooth advertising: ${e.error}');
        return _lastAdvertiser == role || bluetoothWentAway(e.state, e.error);
      });
}

class _AdvertisingRole {
  _AdvertisingRole(this.services, this.readvertise, this.ensureServices, this.localName);

  final List<String> services;
  final Future<void> Function()? readvertise;
  final Future<void> Function()? ensureServices;
  final String? localName;
}
