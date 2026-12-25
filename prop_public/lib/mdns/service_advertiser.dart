// The open build advertises through the OS responder (the `nsd` plugin), which
// covers macOS, iOS, Android and Windows. There is no plugin for Linux.
//
// The in-process responder and the dns_sd bridge exist here by name only: the
// app asks for them in its diagnostics.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:nsd/nsd.dart' as nsd;
import 'package:prop/mdns/mdns_responder.dart';
import 'package:prop/utils/advertised_service_registry.dart';

class AdvertisedService {
  /// Instance name, e.g. 'BikeControl'.
  final String name;

  /// Service type without domain, e.g. '_wahoo-fitness-tnp._tcp'.
  final String type;

  final int port;

  /// The IPv4 address to advertise.
  final InternetAddress address;

  final Map<String, Uint8List> txt;

  /// The mDNS hostname label (without `.local`) to answer for, or null for the
  /// advertiser's own.
  final String? hostLabel;

  AdvertisedService({
    required this.name,
    required this.type,
    required this.port,
    required this.address,
    required this.txt,
    this.hostLabel,
  });
}

abstract class ServiceAdvertisement {
  Future<void> unregister();
}

abstract class ServiceAdvertiser {
  /// Process-wide advertiser the emulators use.
  static ServiceAdvertiser instance = NsdServiceAdvertiser();

  /// The right backend for the current platform.
  static ServiceAdvertiser platformDefault() => NsdServiceAdvertiser();

  Future<ServiceAdvertisement> register(AdvertisedService service);

  /// The IPv4 currently in our advertisements, or null when nothing is
  /// advertised. Backends whose daemon owns the records report
  /// [untrackedAddress].
  ValueListenable<String?> get advertisedAddress => untrackedAddress;

  /// A never-changing null [advertisedAddress] for backends that do not own
  /// their host records.
  static final ValueListenable<String?> untrackedAddress = ValueNotifier<String?>(null);
}

/// An advertiser that can check its advertisement and publish it again.
abstract interface class RecoverableAdvertiser {
  Future<void> recover({bool force = false});

  String? get recoveryStatus;

  /// [recover] on [ServiceAdvertiser.instance] when it supports it.
  static Future<void> recoverInstance({bool force = false}) async {
    final advertiser = ServiceAdvertiser.instance;
    if (advertiser is RecoverableAdvertiser) {
      await (advertiser as RecoverableAdvertiser).recover(force: force);
    }
  }
}

/// Hostname-label rules shared by the backends that publish their own host
/// record. The OS owns that record in the open build.
abstract final class MdnsHostLabel {
  /// [serviceName] turned into a DNS label, or null when it cannot be one.
  static String? derivedFrom(String serviceName) => null;

  /// The stored random label, or a fresh one stored on the spot.
  static String storedRandom() => '';
}

/// The OS-responder backend, through the `nsd` plugin. The OS owns the host
/// records, so [AdvertisedService.address] and [AdvertisedService.hostLabel]
/// only show up in the diagnostics.
class NsdServiceAdvertiser implements ServiceAdvertiser {
  @override
  ValueListenable<String?> get advertisedAddress => ServiceAdvertiser.untrackedAddress;

  @override
  Future<ServiceAdvertisement> register(AdvertisedService service) async {
    if (Platform.isLinux && !Platform.environment.containsKey('FLUTTER_TEST')) {
      throw UnsupportedError('Announcing a service on the network is not available on Linux in this build');
    }
    final registration = await nsd.register(
      nsd.Service(name: service.name, type: service.type, port: service.port, txt: service.txt),
    );
    final record = AdvertisedServiceRegistry.instance.add(
      name: registration.service.name ?? service.name,
      type: service.type,
      port: service.port,
      address: service.address.address,
      txt: service.txt,
    );
    return _NsdAdvertisement(registration, record);
  }
}

class _NsdAdvertisement implements ServiceAdvertisement {
  _NsdAdvertisement(this._registration, this._record);

  final nsd.Registration _registration;
  final AdvertisedRecord _record;

  @override
  Future<void> unregister() async {
    AdvertisedServiceRegistry.instance.remove(_record);
    await nsd.unregister(_registration);
  }
}

/// The in-process mDNS responder backend. Not part of the open build: it
/// registers through the OS responder.
class ResponderServiceAdvertiser implements ServiceAdvertiser {
  static const Duration desktopAnnounceInterval = Duration(seconds: 10);
  static const Duration defaultAnnounceInterval = Duration(seconds: 60);

  final Duration announceInterval;

  ResponderServiceAdvertiser({this.announceInterval = defaultAnnounceInterval});

  /// The dedicated mDNS hostname label (without `.local`) all services share.
  /// Null while nothing is advertised.
  String? get hostLabel => null;

  /// The label pinned by the most recent registration, if any.
  String? get fixedHostLabel => null;

  /// Android only: whether the active responder socket holds the multicast
  /// lock. False when nothing is currently advertised.
  bool get holdsMulticastLock => false;

  /// The most recent mDNS queries this responder saw.
  List<MdnsQueryLogEntry> get recentQueries => const [];

  Future<void> refreshAddress() async {}

  @override
  ValueListenable<String?> get advertisedAddress => ServiceAdvertiser.untrackedAddress;

  @override
  Future<ServiceAdvertisement> register(AdvertisedService service) => NsdServiceAdvertiser().register(service);
}
