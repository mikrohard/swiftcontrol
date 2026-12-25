import 'dart:typed_data';

import 'package:prop/protocol/zp.pb.dart';
import 'package:prop/utils/constants.dart';

/// The messages that drive a trainer's native Zwift virtual shifting.
///
/// Message set, sequence and constants are ported from TrainerHUD
/// (Copyright (c) 2026 Hugo Bourret-Desmarais, MIT; see THIRD_PARTY_NOTICES.md).
abstract final class ZwiftTrainerMessages {
  static const int _opTrainerNotification = 0x03;
  static const int _opTrainerConfigSet = 0x04;

  /// Air and rolling resistance of Zwift's default bike on asphalt: CdA·ρ 0.51
  /// and Crr 0.004 in the protocol's units.
  static const int _windResistance = 5100;
  static const int _rollingResistance = 400;

  static final Uint8List rideOn = Uint8List.fromList(FtmsMdnsConstants.RIDE_ON_FULL);

  /// Sent by Zwift right after the handshake; its meaning is not known.
  static final Uint8List afterHandshake = Uint8List.fromList(const [0x41, 0x08, 0x05]);
  static final Uint8List getDeviceInfo = Uint8List.fromList(const [0x00, 0x08, 0x00]);
  static final Uint8List getGearRatio = Uint8List.fromList(const [0x00, 0x08, 0x88, 0x04]);

  static bool isRideOnResponse(List<int> bytes) {
    final rideOn = FtmsMdnsConstants.RIDE_ON;
    if (bytes.length < rideOn.length) return false;
    for (var i = 0; i < rideOn.length; i++) {
      if (bytes[i] != rideOn[i]) return false;
    }
    return true;
  }

  static Uint8List _configSet(TrainerConfigSet config) =>
      Uint8List.fromList([_opTrainerConfigSet, ...config.writeToBuffer()]);

  /// Selects the virtual gear. A [ratio] of 0 switches virtual shifting off.
  static Uint8List gear(double ratio, {double? bikeKg, double? riderKg}) {
    final sim = TrainerBikeSim()..simulatedVirtualGearRatio = (ratio * 10000).round();
    if (bikeKg != null) sim.simulatedBikeMass = (bikeKg * 100).round();
    if (riderKg != null) sim.simulatedRiderMass = (riderKg * 100).round();
    return _configSet(TrainerConfigSet(bikeSim: sim));
  }

  /// Simulates a grade given in 0.01 %. [full] also sets the constants, needed
  /// once per session and after ERG.
  static Uint8List simulation(int grade001Pct, {required bool full}) {
    final sim = TrainerEnvSim()..simulatedGrade = grade001Pct;
    if (full) {
      sim
        ..simulatedWind = 0
        ..simulatedCW = _windResistance
        ..simulatedCRR = _rollingResistance;
    }
    return _configSet(TrainerConfigSet(envSim: sim));
  }

  static Uint8List targetPower(int watts) => _configSet(TrainerConfigSet(ergPower: watts));

  /// The trainer's own measurements, or null when [bytes] is another message.
  static TrainerNotification? parseNotification(List<int> bytes) {
    if (bytes.isEmpty || bytes.first != _opTrainerNotification) return null;
    try {
      return TrainerNotification.fromBuffer(bytes.sublist(1));
    } catch (_) {
      return null;
    }
  }
}
