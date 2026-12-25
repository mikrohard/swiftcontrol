import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:prop/emulators/ble_definition.dart';
import 'package:prop/emulators/definitions/trainer_own_gear.dart';
import 'package:prop/protocol/zwift_trainer_messages.dart';
import 'package:prop/transports/ble_trainer_transport.dart';
import 'package:prop/transports/trainer_transport.dart';
import 'package:prop/utils/constants.dart';
import 'package:prop/utils/cps_measurement.dart';
import 'package:prop/utils/csc_measurement.dart';
import 'package:prop/utils/indoor_bike_data.dart';
import 'package:prop/utils/shared.dart';
import 'package:universal_ble/universal_ble.dart';

/// A virtual smart trainer that sits between the trainer app and the real one.
///
/// Towards the app it is a plain FTMS + Cycling Power trainer. Towards the real
/// trainer it forwards what the app asks for and adds the gears: over the Zwift
/// trainer protocol where the trainer speaks it (the trainer then simulates the
/// gear ratio itself), otherwise by shifting the grade it sends over FTMS.
///
/// The app and the rider only ever change the wanted state; [_syncLoop] brings
/// the trainer in line with it, one write at a time. Quick shifts therefore
/// collapse into the last one instead of queueing up.
///
/// The Zwift handshake, init sequence, default gears and FTMS fallback follow
/// TrainerHUD (Copyright (c) 2026 Hugo Bourret-Desmarais, MIT; see
/// THIRD_PARTY_NOTICES.md).
class FitnessBikeDefinition extends BleDefinition {
  FitnessBikeDefinition({
    required this.connectedDevice,
    required this.connectedDeviceServices,
    required this.data,
    this.shouldAdvertiseZwift = false,
    TrainerTransport? transport,
  }) : transport = transport ?? BleTrainerTransport(connectedDevice.deviceId);

  final BleDevice connectedDevice;
  final List<BleService> connectedDeviceServices;

  /// A one-line readout, refreshed with every measurement.
  final ValueNotifier<String> data;

  /// Accepted for API compatibility: this build never offers the Zwift service
  /// to the app, so that Zwift does not add its own gears on top of ours.
  final bool shouldAdvertiseZwift;

  /// Upstream I/O transport. Defaults to BLE via the device's id.
  final TrainerTransport transport;

  // ===========================================================================
  // UUIDs
  // ===========================================================================

  static const String FITNESS_MACHINE_SERVICE_UUID = '00001826-0000-1000-8000-00805f9b34fb';
  static const String CYCLING_POWER_SERVICE_UUID = '00001818-0000-1000-8000-00805f9b34fb';

  static const String FITNESS_MACHINE_FEATURE_UUID = '00002acc-0000-1000-8000-00805f9b34fb';
  static const String INDOOR_BIKE_DATA_UUID = '00002ad2-0000-1000-8000-00805f9b34fb';
  static const String SUPPORTED_INCLINATION_RANGE_UUID = '00002ad5-0000-1000-8000-00805f9b34fb';
  static const String SUPPORTED_RESISTANCE_LEVEL_RANGE_UUID = '00002ad6-0000-1000-8000-00805f9b34fb';
  static const String SUPPORTED_POWER_RANGE_UUID = '00002ad8-0000-1000-8000-00805f9b34fb';
  static const String FITNESS_MACHINE_CONTROL_POINT_UUID = '00002ad9-0000-1000-8000-00805f9b34fb';
  static const String FITNESS_MACHINE_STATUS_UUID = '00002ada-0000-1000-8000-00805f9b34fb';
  static const String TRAINING_STATUS_UUID = '00002ad3-0000-1000-8000-00805f9b34fb';

  static const String DEVICE_INFORMATION_CHARACTERISTIC_MANUFACTURER_NAME = "00002a29-0000-1000-8000-00805f9b34fb";
  static const String DEVICE_INFORMATION_CHARACTERISTIC_FIRMWARE_REVISION = "00002a26-0000-1000-8000-00805f9b34fb";
  static const String DEVICE_INFORMATION_CHARACTERISTIC_SERIAL_NUMBER = "00002a25-0000-1000-8000-00805f9b34fb";

  static const String CYCLING_POWER_MEASUREMENT_UUID = '00002a63-0000-1000-8000-00805f9b34fb';
  static const String CYCLING_POWER_FEATURE_UUID = '00002a65-0000-1000-8000-00805f9b34fb';
  static const String _SENSOR_LOCATION_UUID = '00002a5d-0000-1000-8000-00805f9b34fb';
  static const String _CSC_MEASUREMENT_UUID = '00002a5b-0000-1000-8000-00805f9b34fb';

  static const String HEART_RATE_MEASUREMENT_UUID = '00002a37-0000-1000-8000-00805f9b34fb';

  /// Tacx's ANT FE-C over Bluetooth service, used to recognise trainers.
  static const String FEC_BLE_SERVICE_UUID = '6e40fec1-b5a3-f393-e0a9-e50e24dcca9e';

  // ===========================================================================
  // Not part of the open build. Kept so the app compiles; all of it is inert.
  // ===========================================================================

  static const String TACX_TRAINER_SERVICE_UUID = '00000000-0000-0000-0000-0000000000d0';
  static const String TACX_ROAD_FEEL_UUID = '00000000-0000-0000-0000-0000000000d1';

  bool Function()? offerRoadFeel, zwiftRoadFeel, reportGearToApp, gearIndexPageUnwrapped;
  bool Function()? offerTacxTrainerService;
  bool Function()? readTrainerOwnGear, useTrainerOwnGears, resetTrainerOwnGear;
  bool get hasTrainerOwnGearSource => false;
  bool get hasTrainerOwnGearService => false;
  bool get trainerShiftsByItself => false;
  bool get trainerShifterConnected => false;
  String? get trainerOwnGearSummary => null;
  String? get foreignControlSummary => null;
  final foreignControllerSuspected = ValueNotifier(false);
  final appSendsNoWind = ValueNotifier(false);
  final trainerGearsInEffect = ValueNotifier(false);
  final trainerOwnShifter = ValueNotifier<({String name})?>(null);
  final trainerOwnGear = ValueNotifier<TrainerOwnGear?>(null);
  TrainerOwnGear? get shownTrainerOwnGear => null;
  void reportTrainerOwnGear(TrainerOwnGear? gear) {}
  void syncTrainerOwnGear() {}

  final ValueNotifier<ZwiftGearEchoVerdict?> gearEchoVerdict = ValueNotifier(null);
  final ValueNotifier<bool> trackResistanceRefused = ValueNotifier(false);
  final ValueNotifier<ChainPositionHint> _chainPositionHintN = ValueNotifier(ChainPositionHint.none);
  ValueListenable<ChainPositionHint> get chainPositionHint => _chainPositionHintN;
  final ValueNotifier<double?> _estimatedChainRatioN = ValueNotifier(null);
  ValueListenable<double?> get estimatedChainRatio => _estimatedChainRatioN;
  bool get isSmartBike => false;
  bool get forcedOffNativeShifting => false;
  String get gearEchoSummary => 'n/a';
  String? get ftmsStartSummary => null;
  String? get ergFollowSummary => null;
  bool get supportsClimbRelay => false;
  Future<bool> writeClimbInclineUpstream(int grade001Pct) async => false;

  // ===========================================================================
  // What the trainer offers
  // ===========================================================================

  static const _zwiftServices = {
    FtmsMdnsConstants.ZWIFT_PLAY_SERVICE_UUID_LC,
    FtmsMdnsConstants.ZWIFT_RIDE_CUSTOM_SERVICE_UUID,
  };

  ({String service, BleCharacteristic characteristic})? _upstream(String characteristic, {Set<String>? services}) {
    for (final service in connectedDeviceServices) {
      if (services != null && !services.contains(service.uuid.toLowerCase())) continue;
      for (final c in service.characteristics) {
        if (c.uuid.toLowerCase() == characteristic) return (service: service.uuid, characteristic: c);
      }
    }
    return null;
  }

  late final _ftmsControlPoint = _upstream(FITNESS_MACHINE_CONTROL_POINT_UUID);
  late final _zwiftSyncRx = _upstream(
    FtmsMdnsConstants.ZWIFT_SYNC_RX_CHARACTERISTIC_UUID_LC,
    services: _zwiftServices,
  );

  /// Every delivery this trainer can actually carry.
  Set<TrainerControlProtocol> get supportedControlProtocols => {
    if (_ftmsControlPoint != null) TrainerControlProtocol.ftms,
    if (_zwiftSyncRx != null) TrainerControlProtocol.zwiftHub,
  };

  TrainerControlProtocol? _protocolOverride;

  /// The rider's forced delivery, or null for auto.
  TrainerControlProtocol? get controlProtocolOverride => _protocolOverride;

  /// The delivery the trainer is actually driven over.
  TrainerControlProtocol get controlProtocol {
    final supported = supportedControlProtocols;
    final forced = _protocolOverride;
    if (forced == TrainerControlProtocol.ftms && supported.contains(forced)) return forced!;
    final zwift = _zwiftSyncRx != null && (_handshake != _Handshake.failed || _ftmsControlPoint == null);
    return zwift ? TrainerControlProtocol.zwiftHub : TrainerControlProtocol.ftms;
  }

  void setControlProtocolOverride(TrainerControlProtocol? protocol) {
    if (_protocolOverride == protocol) return;
    final before = controlProtocol;
    _protocolOverride = protocol;
    if (protocol == TrainerControlProtocol.zwiftHub && _handshake == _Handshake.failed) {
      _handshake = _Handshake.notStarted;
    }
    if (!_running || controlProtocol == before) return;
    if (before == TrainerControlProtocol.zwiftHub) _releaseVirtualGear();
    _forgetSentState();
    unawaited(_openControl());
  }

  /// The machine and target setting flags from the trainer's FTMS Feature
  /// characteristic; null until read.
  final ValueNotifier<({int machine, int target})?> trainerFeature = ValueNotifier(null);

  Uint8List? _trainerPowerRange;

  static const _machineFlagNames = [
    'averageSpeed', 'cadence', 'totalDistance', 'inclination', 'elevationGain', 'pace', 'stepCount', //
    'resistanceLevel', 'strideCount', 'expendedEnergy', 'heartRate', 'metabolicEquivalent', 'elapsedTime',
    'remainingTime', 'powerMeasurement', 'forceOnBelt', 'userDataRetention',
  ];
  static const _targetFlagNames = [
    'speed', 'inclination', 'resistance', 'power', 'heartRate', 'expendedEnergy', 'stepNumber', //
    'strideNumber', 'distance', 'trainingTime', 'timeInTwoHeartRateZones', 'timeInThreeHeartRateZones',
    'timeInFiveHeartRateZones', 'indoorBikeSimulation', 'wheelCircumference', 'spinDown', 'targetedCadence',
  ];

  static List<String> _flagNames(int flags, List<String> names) => [
    for (var i = 0; i < names.length; i++)
      if (flags & (1 << i) != 0) names[i],
  ];

  List<String>? get trainerFtmsMachineFeatureFlagNames {
    final feature = trainerFeature.value;
    return feature == null ? null : _flagNames(feature.machine, _machineFlagNames);
  }

  List<String>? get trainerFtmsTargetSettingFlagNames {
    final feature = trainerFeature.value;
    return feature == null ? null : _flagNames(feature.target, _targetFlagNames);
  }

  /// Compact FTMS capability line for the support bundle.
  String get ftmsCapabilitySummary => trainerFtmsTargetSettingFlagNames?.join('+') ?? '';

  Future<void> probeTrainerFeatures() async {
    final feature = _upstream(FITNESS_MACHINE_FEATURE_UUID);
    if (feature == null) return;
    try {
      final bytes = await transport.read(feature.service, FITNESS_MACHINE_FEATURE_UUID);
      if (bytes.length < 8 || _disposed) return;
      final d = ByteData.sublistView(bytes);
      trainerFeature.value = (machine: d.getUint32(0, Endian.little), target: d.getUint32(4, Endian.little));
      final range = _upstream(SUPPORTED_POWER_RANGE_UUID);
      if (range == null) return;
      final power = await transport.read(range.service, SUPPORTED_POWER_RANGE_UUID);
      if (power.length >= 6) _trainerPowerRange = power;
    } catch (e) {
      Logger.warn('Trainer: reading its features failed: $e');
    }
  }

  // ===========================================================================
  // Gears
  // ===========================================================================

  static const int minGear = 1;

  /// Zwift's 24 virtual gears.
  static const List<double> _zwiftGears = [
    0.75, 0.87, 0.99, 1.11, 1.23, 1.38, 1.53, 1.68, 1.86, 2.04, 2.22, 2.40, //
    2.61, 2.82, 3.03, 3.24, 3.49, 3.74, 3.99, 4.24, 4.54, 4.84, 5.14, 5.49,
  ];

  /// Zwift's starting gear. Where the grade over FTMS is left as it is.
  static const double _neutralRatio = 2.40;

  static List<double> get defaultGearRatios => List.of(_zwiftGears);

  /// Zwift's range spread over [count] gears.
  static List<double> defaultGearRatiosFor(int count) {
    if (count == _zwiftGears.length) return defaultGearRatios;
    if (count <= 1) return [_neutralRatio];
    return [
      for (var i = 0; i < count; i++) _interpolated(i * (_zwiftGears.length - 1) / (count - 1)),
    ];
  }

  static double _interpolated(double position) {
    final low = position.floor();
    final high = math.min(low + 1, _zwiftGears.length - 1);
    final ratio = _zwiftGears[low] + (_zwiftGears[high] - _zwiftGears[low]) * (position - low);
    return (ratio * 100).round() / 100;
  }

  static int _neutralGearOf(List<double> ratios) {
    var best = 0;
    for (var i = 1; i < ratios.length; i++) {
      if ((ratios[i] - _neutralRatio).abs() < (ratios[best] - _neutralRatio).abs()) best = i;
    }
    return best + 1;
  }

  final ValueNotifier<List<double>> gearRatios = ValueNotifier(defaultGearRatios);
  late final ValueNotifier<int> currentGear = ValueNotifier(neutralGear);

  /// The ratio of the current gear, front ring included.
  late final ValueNotifier<double> gearRatio = ValueNotifier(_displayedRatio);

  int get maxGear => gearRatios.value.length;
  int get neutralGear => _neutralGearOf(gearRatios.value);

  double get _frontFactor =>
      _frontShiftEnabled && _frontRingN.value == FrontRing.large ? _largeChainringTeeth / _smallChainringTeeth : 1;

  double get _displayedRatio => gearRatios.value[currentGear.value - 1] * _frontFactor;

  /// Scales an absolute ratio to the gear the rider's real chain is in, as
  /// TrainerHUD's "scale by physical gear": 1 for the reference 42/14.
  double get _chainFactor => _realChainSetByRider && _realChainRatio > 0 ? 3.0 / _realChainRatio : 1;

  double get _wantedRatio => _displayedRatio * _difficultyPctN.value / 100;

  void _gearChanged() {
    gearRatio.value = _displayedRatio;
    _requestSync();
  }

  void _applyRatios(List<double> ratios) {
    final wasNeutral = currentGear.value == neutralGear;
    gearRatios.value = List.of(ratios);
    currentGear.value = wasNeutral ? neutralGear : currentGear.value.clamp(minGear, maxGear);
    _gearChanged();
  }

  void setMaxGear(int maxGear) {
    if (maxGear < 1 || maxGear == this.maxGear) return;
    _applyRatios(defaultGearRatiosFor(maxGear));
  }

  void setGearRatios(List<double> list) {
    if (list.isEmpty || list.any((r) => r <= 0) || listEquals(list, gearRatios.value)) return;
    _applyRatios(list);
  }

  void setGearRatio(int gear, double v) {
    if (gear < minGear || gear > maxGear || v <= 0) return;
    _applyRatios(List.of(gearRatios.value)..[gear - 1] = v);
  }

  void resetGearRatios() => _applyRatios(defaultGearRatiosFor(maxGear));

  /// Moves to gear [i]. Returns whether the gear changed. In ERG that ends the
  /// ERG hold, unless [keepErg].
  bool setTargetGear(int i, {bool keepErg = false}) {
    final next = i.clamp(minGear, maxGear);
    final changed = next != currentGear.value;
    currentGear.value = next;
    if (changed) _shifted(keepErg: keepErg);
    if (!changed && trainerMode.value == TrainerMode.simMode) trainerMode.value = TrainerMode.simModeVirtualShifting;
    return changed;
  }

  void _shifted({required bool keepErg}) {
    if (trainerMode.value != TrainerMode.ergMode) {
      trainerMode.value = TrainerMode.simModeVirtualShifting;
    } else if (keepErg) {
      _resumeVirtualShifting = true;
    } else {
      exitErgMode(toVirtualShifting: true);
    }
    _gearChanged();
  }

  bool shiftUp({bool keepErg = false}) => setTargetGear(currentGear.value + 1, keepErg: keepErg);

  bool shiftDown({bool keepErg = false}) => setTargetGear(currentGear.value - 1, keepErg: keepErg);

  bool _frontShiftEnabled = false;
  int _smallChainringTeeth = 34;
  int _largeChainringTeeth = 50;
  final ValueNotifier<FrontRing> _frontRingN = ValueNotifier<FrontRing>(FrontRing.small);
  ValueListenable<FrontRing> get frontRing => _frontRingN;
  int get smallChainringTeeth => _smallChainringTeeth;
  int get largeChainringTeeth => _largeChainringTeeth;
  bool get frontShiftEnabled => _frontShiftEnabled;

  void setFrontShiftEnabled(bool enabled) {
    if (enabled == _frontShiftEnabled) return;
    _frontShiftEnabled = enabled;
    if (!enabled) _frontRingN.value = FrontRing.small;
    _gearChanged();
  }

  void setChainringTeeth(int small, int large) {
    if (small <= 0 || large <= 0 || (small == _smallChainringTeeth && large == _largeChainringTeeth)) return;
    _smallChainringTeeth = small;
    _largeChainringTeeth = large;
    _frontRingN.value = FrontRing.small;
    _gearChanged();
  }

  bool toggleFrontChainring({bool keepErg = false}) {
    if (!_frontShiftEnabled) return false;
    _frontRingN.value = _frontRingN.value == FrontRing.small ? FrontRing.large : FrontRing.small;
    _shifted(keepErg: keepErg);
    return true;
  }

  /// Per-trainer scale on every gear's resistance, in percent.
  static const int defaultDifficultyPct = 100;
  static const int minDifficultyPct = 50;
  static const int maxDifficultyPct = 200;

  final ValueNotifier<int> _difficultyPctN = ValueNotifier<int>(defaultDifficultyPct);
  ValueListenable<int> get difficultyPct => _difficultyPctN;

  void setDifficultyPct(int pct) {
    _difficultyPctN.value = pct.clamp(minDifficultyPct, maxDifficultyPct);
    _requestSync();
  }

  /// The rider's real chain on the trainer (chainring / cog).
  double _realChainRatio = 2.0;
  bool _realChainSetByRider = false;
  double get realChainRatio => _realChainRatio;

  void setRealChainRatio(double ratio, {bool? setByRider}) {
    _realChainRatio = ratio;
    if (setByRider != null) _realChainSetByRider = setByRider;
    _requestSync();
  }

  final ValueNotifier<double> _bicycleWeightN = ValueNotifier(10.0);
  final ValueNotifier<double> _riderWeightN = ValueNotifier(70.0);
  ValueListenable<double> get bicycleWeightKg => _bicycleWeightN;
  ValueListenable<double> get riderWeightKg => _riderWeightN;

  void setBicycleWeightKg(double bikeWeightKg) {
    _bicycleWeightN.value = bikeWeightKg;
    _requestSync();
  }

  void setRiderWeightKg(double riderWeightKg) {
    _riderWeightN.value = riderWeightKg;
    _requestSync();
  }

  // ===========================================================================
  // Virtual shifting mode: this build only simulates the grade
  // ===========================================================================

  final ValueNotifier<VirtualShiftingMode> virtualShiftingMode = ValueNotifier(VirtualShiftingMode.trackResistance);
  VirtualShiftingMode get effectiveVirtualShiftingMode => VirtualShiftingMode.trackResistance;
  VirtualShiftingMode get defaultVirtualShiftingMode => VirtualShiftingMode.trackResistance;

  bool supportsVirtualShiftingMode(VirtualShiftingMode value) =>
      value == VirtualShiftingMode.trackResistance && supportedControlProtocols.isNotEmpty;

  /// A mode this build does not have (a config saved by the store version) is
  /// ignored rather than shown as if it were in use.
  void setVirtualShiftingMode(VirtualShiftingMode mode) {}

  void useDefaultVirtualShiftingMode() {}

  /// Only the target power mode uses the filtered cadence.
  final ValueNotifier<bool> _cadenceFilterEnabledN = ValueNotifier(false);
  ValueListenable<bool> get cadenceFilterEnabled => _cadenceFilterEnabledN;
  void setCadenceFilterEnabled(bool enabled) => _cadenceFilterEnabledN.value = enabled;
  int get filteredCadence => cadenceRpm.value ?? 0;

  // ===========================================================================
  // Mode, grade and ERG: the wanted state
  // ===========================================================================

  static const int _maxErgW = 2000;

  final ValueNotifier<TrainerMode> trainerMode = ValueNotifier(TrainerMode.simMode);

  /// The ERG target in watts, null outside ERG.
  final ValueNotifier<int?> ergTargetPower = ValueNotifier(null);
  ValueListenable<int?> get targetPowerW => ergTargetPower;

  bool _manualErg = false;
  bool get isManualErg => _manualErg;

  bool _resumeVirtualShifting = false;
  bool get resumesVirtualShiftingAfterErg => _resumeVirtualShifting;

  int? _lastErgTarget;

  /// The last ERG target the rider rode, in watts.
  int? get lastErgTarget => _lastErgTarget;

  /// The app's own ERG target, before [adjustIntensity].
  int _appErgW = 0;
  double _intensity = 1;

  void _enterErg(int watts, {required bool manual}) {
    final target = watts.clamp(0, _maxErgW);
    if (trainerMode.value != TrainerMode.ergMode) {
      _resumeVirtualShifting = trainerMode.value == TrainerMode.simModeVirtualShifting;
      _riddenInErg = false;
    }
    _manualErg = manual;
    _lastErgTarget = target;
    ergTargetPower.value = target;
    trainerMode.value = TrainerMode.ergMode;
    _requestSync();
  }

  /// The rider's own ERG hold. The app's grades are kept for afterwards; an ERG
  /// target from the app takes over.
  void setManualErgPower(num watts) => _enterErg(watts.round(), manual: true);

  void exitErgMode({bool toVirtualShifting = false}) {
    if (trainerMode.value != TrainerMode.ergMode) return;
    final gears = toVirtualShifting || _resumeVirtualShifting;
    _stopLowCadenceTimer();
    _manualErg = false;
    _resumeVirtualShifting = false;
    ergTargetPower.value = null;
    trainerMode.value = gears ? TrainerMode.simModeVirtualShifting : TrainerMode.simMode;
    _requestSync();
  }

  /// Scales the ERG target the app sent, in steps of [d].
  void adjustIntensity(double d) {
    _intensity = (_intensity + d).clamp(0.5, 1.5);
    if (trainerMode.value == TrainerMode.ergMode && !_manualErg) _enterAppErg();
  }

  void _enterAppErg() => _enterErg((_appErgW * _intensity).round(), manual: false);

  /// The grade the trainer simulates, in 0.01 %, before the gears.
  final ValueNotifier<int> _simGradeN = ValueNotifier<int>(0);
  ValueListenable<int> get simGrade => _simGradeN;

  final ValueNotifier<int> _appGradeN = ValueNotifier<int>(0);

  /// The grade the trainer app sent, before BikeControl's own adjustments.
  ValueListenable<int> get appGrade => _appGradeN;

  final ValueNotifier<bool> _gradeSmoothingN = ValueNotifier(false);
  ValueListenable<bool> get gradeSmoothingEnabled => _gradeSmoothingN;

  void setGradeSmoothingEnabled(bool gradeSmoothing) {
    _gradeSmoothingN.value = gradeSmoothing;
    _followAppGrade();
  }

  /// A change up to this much is applied at once, in 0.01 %.
  static const int _smoothingThreshold = 50;

  /// With smoothing, a jump in the app's grade is spread over a few seconds:
  /// each step (one per app message or second) covers half of what is left.
  void _followAppGrade() {
    final gap = _appGradeN.value - _simGradeN.value;
    if (gap == 0) return;
    final jump = !_gradeSmoothingN.value || !_running || gap.abs() <= _smoothingThreshold;
    _simGradeN.value += jump ? gap : gap ~/ 2;
    _requestSync();
  }

  /// The last 0x11 parameters from the app besides the grade: passed on as they
  /// are to an FTMS trainer. Defaults: no wind, Crr 0.004, Cw 0.51.
  int _wind = 0;
  int _crr = 0x28;
  int _cw = 0x33;

  /// Holds the trainer at [grade001Pct] (0.01 % units) for calibration.
  void setCalibrationGrade(int grade001Pct) {
    exitErgMode();
    trainerMode.value = TrainerMode.simModeVirtualShifting;
    _appGradeN.value = grade001Pct;
    _simGradeN.value = grade001Pct;
    _requestSync();
  }

  TrainerControlSnapshot captureControlState() => TrainerControlSnapshot(
    mode: trainerMode.value,
    manualErg: _manualErg,
    ergTarget: ergTargetPower.value,
    grade001Pct: _appGradeN.value,
  );

  void restoreControlState(TrainerControlSnapshot snapshot) {
    _appGradeN.value = snapshot.grade001Pct;
    _simGradeN.value = snapshot.grade001Pct;
    final target = snapshot.ergTarget;
    if (snapshot.mode == TrainerMode.ergMode && target != null) {
      _enterErg(target, manual: snapshot.manualErg);
    } else {
      exitErgMode();
      trainerMode.value = snapshot.mode;
    }
    _requestSync();
  }

  // --- Power lock release ----------------------------------------------------

  /// Cadence below which a manual ERG lock counts as stopped, rpm.
  static const int powerLockReleaseCadenceRpm = 25;

  /// How long the cadence has to stay below [powerLockReleaseCadenceRpm].
  static const Duration powerLockReleaseAfter = Duration(seconds: 3);

  bool _powerLockAutoRelease = true;

  /// Whether a manual ERG lock lets go when the rider stops pedalling.
  bool get powerLockAutoRelease => _powerLockAutoRelease;

  void setPowerLockAutoRelease(bool enabled) => _powerLockAutoRelease = enabled;

  /// Called after a manual ERG lock was released for low cadence.
  void Function()? onPowerLockReleased;

  /// A lock set at a standstill waits for the rider to start.
  bool _riddenInErg = false;
  Timer? _lowCadenceTimer;

  void _stopLowCadenceTimer() {
    _lowCadenceTimer?.cancel();
    _lowCadenceTimer = null;
  }

  void _watchPowerLock() {
    final cadence = cadenceRpm.value;
    if (!_manualErg || !_powerLockAutoRelease || cadence == null) return _stopLowCadenceTimer();
    if (cadence >= powerLockReleaseCadenceRpm) {
      _riddenInErg = true;
      return _stopLowCadenceTimer();
    }
    if (!_riddenInErg) return;
    _lowCadenceTimer ??= Timer(powerLockReleaseAfter, () {
      _lowCadenceTimer = null;
      if (!_manualErg) return;
      exitErgMode();
      onPowerLockReleased?.call();
    });
  }

  // ===========================================================================
  // Measurements
  // ===========================================================================

  final ValueNotifier<int?> powerW = ValueNotifier(null);
  final ValueNotifier<int?> cadenceRpm = ValueNotifier(null);
  final ValueNotifier<double?> speedKph = ValueNotifier(null);
  final ValueNotifier<int?> heartRateBpm = ValueNotifier(null);

  int? _trainerPower, _trainerCadence, _trainerHeartRate;
  int? _externalPower, _externalCadence, _externalHeartRate;

  int? get trainerOwnPowerW => _trainerPower;
  int? get trainerOwnCadenceRpm => _trainerCadence;
  int? get trainerOwnHeartRateBpm => _trainerHeartRate;

  /// Rider metrics sourced by the app rather than the trainer; null hands the
  /// metric back to the trainer.
  void setExternalHeartRate(int? bpm) {
    _externalHeartRate = bpm;
    _publishMetrics();
  }

  void setExternalCadence(int? rpm) {
    _externalCadence = rpm;
    _publishMetrics();
  }

  void setExternalPower(int? watts) {
    _externalPower = watts;
    _publishMetrics();
  }

  void _publishMetrics() {
    if (_disposed) return;
    powerW.value = _externalPower ?? _trainerPower;
    cadenceRpm.value = _externalCadence ?? _trainerCadence;
    heartRateBpm.value = _externalHeartRate ?? _trainerHeartRate;
    data.value = '${powerW.value ?? '--'} W · ${cadenceRpm.value ?? '--'} rpm';
    _watchPowerLock();
  }

  /// How long a better source has to be silent before the next one is used.
  static const _sourceTimeout = Duration(seconds: 2);

  /// Silence after which the rider counts as stopped: many trainers simply stop
  /// notifying.
  static const _silenceTimeout = Duration(seconds: 5);

  /// When each metric last came from which source; a lower index is a better
  /// source.
  final _lastSample = <String, ({_Source source, Duration at})>{};
  final _clock = clock.stopwatch()..start();

  bool _accepts(String metric, _Source source) {
    final last = _lastSample[metric];
    final now = _clock.elapsed;
    if (last != null && last.source.index < source.index && now - last.at < _sourceTimeout) return false;
    _lastSample[metric] = (source: source, at: now);
    return true;
  }

  void _onSample(_Source source, {int? power, int? cadence, double? speed, int? heartRate}) {
    if (power != null && _accepts('power', source)) _trainerPower = power;
    if (cadence != null && _accepts('cadence', source)) _trainerCadence = cadence;
    if (speed != null && _accepts('speed', source)) speedKph.value = speed;
    if (heartRate != null && heartRate > 0 && _accepts('heartRate', source)) _trainerHeartRate = heartRate;
    _publishMetrics();
  }

  void _dropSilentMetrics() {
    final now = _clock.elapsed;
    bool silent(String metric) {
      final last = _lastSample[metric];
      if (last == null || now - last.at < _silenceTimeout) return false;
      _lastSample.remove(metric);
      return true;
    }

    var changed = false;
    if (silent('power')) {
      _trainerPower = 0;
      changed = true;
    }
    if (silent('cadence')) {
      _trainerCadence = 0;
      changed = true;
    }
    if (silent('heartRate')) {
      _trainerHeartRate = null;
      changed = true;
    }
    if (silent('speed')) speedKph.value = 0;
    if (changed) _publishMetrics();
  }

  @visibleForTesting
  void simulateTrainerSampleForTesting({int? cadence, int? powerW}) =>
      _onSample(_Source.ftms, cadence: cadence, power: powerW);

  @visibleForTesting
  void setDebugValues() {
    _onSample(_Source.ftms, power: 250, cadence: 90, speed: 32);
    setTargetGear(12);
  }

  CpsMeasurement? _lastCps;
  CscMeasurement? _lastCsc;

  /// A value from the trainer.
  @override
  void onNotification(String characteristic, Uint8List bytes) {
    if (_disposed) return;
    switch (characteristic.toLowerCase()) {
      case INDOOR_BIKE_DATA_UUID:
        final sample = IndoorBikeData.parse(bytes);
        if (sample == null) return;
        _onSample(
          _Source.ftms,
          power: sample.powerW,
          cadence: sample.cadenceRpm,
          speed: sample.speedKph,
          heartRate: sample.heartRateBpm,
        );
      case CYCLING_POWER_MEASUREMENT_UUID:
        final sample = CpsMeasurement.parse(bytes);
        if (sample == null) return;
        final last = _lastCps;
        _lastCps = sample;
        _onSample(
          _Source.cyclingPower,
          power: sample.powerWatts,
          cadence: last == null ? null : cpsCadenceRpm(last, sample),
        );
      case _CSC_MEASUREMENT_UUID:
        final sample = CscMeasurement.parse(bytes);
        if (sample == null) return;
        final last = _lastCsc;
        _lastCsc = sample;
        if (last != null) _onSample(_Source.speedCadence, cadence: cscCadenceRpm(last, sample));
      case HEART_RATE_MEASUREMENT_UUID:
        if (bytes.length < 2) return;
        final wide = bytes[0] & 0x01 != 0 && bytes.length >= 3;
        _onSample(_Source.ftms, heartRate: wide ? bytes[1] | (bytes[2] << 8) : bytes[1]);
      case FITNESS_MACHINE_CONTROL_POINT_UUID:
        _onControlPointResponse(bytes);
        return;
      case FITNESS_MACHINE_STATUS_UUID:
        // Control permission lost: ask again before the next command.
        if (bytes.isNotEmpty && bytes.first == 0xFF) _ftmsControlGranted = false;
        return;
      case FtmsMdnsConstants.ZWIFT_SYNC_TX_CHARACTERISTIC_UUID_LC:
        if (ZwiftTrainerMessages.isRideOnResponse(bytes)) _rideOnAnswer?.complete();
        _rideOnAnswer = null;
        return;
      case FtmsMdnsConstants.ZWIFT_ASYNC_CHARACTERISTIC_UUID_LC:
        final sample = ZwiftTrainerMessages.parseNotification(bytes);
        if (sample == null) return;
        _onSample(
          _Source.zwift,
          power: sample.power,
          cadence: sample.cadence,
          speed: sample.bikeSpeed * 3.6 / 100,
        );
      default:
        return;
    }
    _notifyApp();
  }

  // ===========================================================================
  // Driving the trainer
  // ===========================================================================

  bool _running = false;
  bool _disposed = false;
  Timer? _ticker;
  int _ticks = 0;

  /// Whether the definition is live: listening to the trainer and feeding the
  /// app once a second.
  bool get isSubscribedToTrainer => _running;

  void subscribeToTrainer() {
    if (_running || _disposed) return;
    _running = true;
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    unawaited(_subscribeUpstream().then((_) => _openControl()));
  }

  void _tick() {
    _dropSilentMetrics();
    _followAppGrade();
    _advanceCranks();
    _notifyApp();
    if (++_ticks % 5 == 0) {
      _keepAlive = true;
      _requestSync();
    }
  }

  Future<void> _subscribeUpstream() async {
    const wanted = [
      INDOOR_BIKE_DATA_UUID,
      CYCLING_POWER_MEASUREMENT_UUID,
      _CSC_MEASUREMENT_UUID,
      HEART_RATE_MEASUREMENT_UUID,
      FITNESS_MACHINE_CONTROL_POINT_UUID,
      FITNESS_MACHINE_STATUS_UUID,
      FtmsMdnsConstants.ZWIFT_ASYNC_CHARACTERISTIC_UUID_LC,
      FtmsMdnsConstants.ZWIFT_SYNC_TX_CHARACTERISTIC_UUID_LC,
    ];
    for (final uuid in wanted) {
      final target = _upstream(uuid);
      if (target == null || _disposed) continue;
      final properties = target.characteristic.properties;
      try {
        await transport.subscribe(
          target.service,
          uuid,
          indicate:
              properties.contains(CharacteristicProperty.indicate) &&
              !properties.contains(CharacteristicProperty.notify),
        );
      } catch (e) {
        Logger.warn('Trainer: subscribing to $uuid failed: $e');
      }
    }
  }

  // --- Zwift handshake -------------------------------------------------------

  static const _rideOnAttempts = 3;
  static const _rideOnTimeout = Duration(seconds: 4);
  static const _initSpacing = Duration(milliseconds: 150);

  _Handshake _handshake = _Handshake.notStarted;
  Completer<void>? _rideOnAnswer;

  /// Whether the trainer can be driven: its protocol is settled and opened.
  bool _controlOpen = false;

  /// Compact Zwift handshake line for the support bundle.
  String get zwiftHandshakeSummary {
    if (_zwiftSyncRx == null) return 'n/a';
    if (controlProtocol == TrainerControlProtocol.ftms && _protocolOverride == TrainerControlProtocol.ftms) {
      return 'skipped';
    }
    return _handshake.label;
  }

  /// Bumped by every [_openControl], so that a handshake overtaken by a
  /// protocol switch stops.
  int _openGeneration = 0;

  Future<void> _openControl() async {
    final generation = ++_openGeneration;
    bool stale() => _disposed || generation != _openGeneration;
    _controlOpen = false;
    if (controlProtocol == TrainerControlProtocol.zwiftHub && _handshake != _Handshake.done) {
      _handshake = _Handshake.pending;
      final accepted = await _rideOn(stale);
      if (stale()) return;
      _handshake = accepted ? _Handshake.done : _Handshake.failed;
      if (accepted) {
        Logger.event('Trainer accepted the Zwift handshake: native virtual shifting');
      } else {
        Logger.event('Trainer did not answer the Zwift handshake: virtual shifting over FTMS');
      }
    }
    if (stale()) return;
    if (_usesZwift) await _initZwift(stale);
    if (stale()) return;
    _controlOpen = true;
    // An FTMS trainer is left alone until there is something to ask of it.
    if (_syncWanted) _requestSync();
  }

  bool get _usesZwift => controlProtocol == TrainerControlProtocol.zwiftHub && _handshake == _Handshake.done;

  Future<bool> _rideOn(bool Function() stale) async {
    for (var attempt = 0; attempt < _rideOnAttempts && !stale(); attempt++) {
      final answer = _rideOnAnswer = Completer<void>();
      try {
        await _writeZwift(ZwiftTrainerMessages.rideOn);
        await answer.future.timeout(_rideOnTimeout);
        return true;
      } on TimeoutException {
        Logger.warn('Trainer: no answer to RideOn (attempt ${attempt + 1})');
      } catch (e) {
        Logger.warn('Trainer: RideOn failed: $e');
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
    return false;
  }

  Future<void> _initZwift(bool Function() stale) async {
    final ratio = _wantedRatio * _chainFactor;
    final grade = _simGradeN.value;
    final bike = _bicycleWeightN.value;
    final rider = _riderWeightN.value;
    final steps = [
      ZwiftTrainerMessages.afterHandshake,
      ZwiftTrainerMessages.gear(ratio, bikeKg: bike, riderKg: rider),
      ZwiftTrainerMessages.getDeviceInfo,
      ZwiftTrainerMessages.simulation(grade, full: true),
      ZwiftTrainerMessages.gear(ratio),
      ZwiftTrainerMessages.getGearRatio,
    ];
    try {
      for (final step in steps) {
        if (stale()) return;
        await _writeZwift(step);
        await Future<void>.delayed(_initSpacing);
      }
      _sentRatio = ratio;
      _sentGrade = grade;
      _sentWeights = (bike, rider);
      _recordWrite('gear', ok: true);
    } catch (e) {
      Logger.warn('Trainer: Zwift init failed: $e');
      _recordWrite('gear', ok: false);
    }
    // Whatever changed meanwhile, or did not get through.
    _syncWanted = true;
  }

  Future<void> _writeZwift(Uint8List bytes) {
    final target = _zwiftSyncRx!;
    return transport.write(
      target.service,
      FtmsMdnsConstants.ZWIFT_SYNC_RX_CHARACTERISTIC_UUID_LC,
      bytes,
      withoutResponse: !target.characteristic.properties.contains(CharacteristicProperty.write),
    );
  }

  /// Hands the drivetrain back to the trainer.
  void _releaseVirtualGear() {
    if (_handshake != _Handshake.done) return;
    unawaited(_writeZwift(ZwiftTrainerMessages.gear(0)).then((_) {}, onError: (Object _) {}));
  }

  // --- Bringing the trainer in line -------------------------------------------

  bool _syncWanted = false;
  bool _syncing = false;
  bool _keepAlive = false;

  double? _sentRatio;
  int? _sentGrade;
  int? _sentErg;
  (double, double)? _sentWeights;
  (int, int, int, int)? _sentSimulation;

  /// The most recent upstream control write, or null before the first one.
  ControlWriteResult? get lastControlWrite => _lastControlWrite;
  ControlWriteResult? _lastControlWrite;

  void _recordWrite(String op, {required bool ok}) =>
      _lastControlWrite = ControlWriteResult(at: DateTime.now(), ok: ok, op: op);

  void _forgetSentState() {
    _sentRatio = null;
    _sentGrade = null;
    _sentErg = null;
    _sentWeights = null;
    _sentSimulation = null;
    _ftmsControlGranted = false;
  }

  void _requestSync() {
    // Settings alone are no reason to take control of an FTMS trainer.
    if (!_usesZwift && _sentSimulation == null && _sentErg == null && trainerMode.value == TrainerMode.simMode) return;
    _syncWanted = true;
    if (!_running || !_controlOpen || _syncing || _disposed) return;
    unawaited(_syncLoop());
  }

  Future<void> _syncLoop() async {
    _syncing = true;
    try {
      // Whoever changed the state may not be done with it yet.
      await null;
      while (_syncWanted && _controlOpen && !_disposed) {
        _syncWanted = false;
        var op = 'erg';
        try {
          if (trainerMode.value == TrainerMode.ergMode) {
            await _syncErg();
          } else {
            op = 'sim';
            _usesZwift ? await _syncZwift() : await _syncFtms();
          }
        } catch (e) {
          // What was not sent stays noted as such; the 5 s keep-alive retries.
          Logger.warn('Trainer: control write failed: $e');
          _recordWrite(op, ok: false);
        }
      }
    } finally {
      _syncing = false;
    }
  }

  Future<void> _syncErg() async {
    final target = ergTargetPower.value;
    if (target == null || target == _sentErg) return;
    if (_ftmsControlPoint != null) {
      await _ftmsCommand([0x05, target & 0xFF, target >> 8]);
    } else if (_usesZwift) {
      await _writeZwift(ZwiftTrainerMessages.targetPower(target));
    } else {
      return;
    }
    _sentErg = target;
    _recordWrite('erg', ok: true);
  }

  Future<void> _syncZwift() async {
    final afterErg = _sentErg != null;
    final keepAlive = _keepAlive;
    _keepAlive = false;

    final grade = _simGradeN.value;
    final full = afterErg || _sentGrade == null;
    if (full || keepAlive || grade != _sentGrade) {
      await _writeZwift(ZwiftTrainerMessages.simulation(grade, full: full));
      _sentGrade = grade;
      _recordWrite('sim', ok: true);
    }

    final ratio = _wantedRatio * _chainFactor;
    final weights = (_bicycleWeightN.value, _riderWeightN.value);
    if (afterErg || ratio != _sentRatio || weights != _sentWeights) {
      await _writeZwift(
        weights == _sentWeights
            ? ZwiftTrainerMessages.gear(ratio)
            : ZwiftTrainerMessages.gear(ratio, bikeKg: weights.$1, riderKg: weights.$2),
      );
      _sentRatio = ratio;
      _sentWeights = weights;
      _recordWrite('gear', ok: true);
      await _writeZwift(ZwiftTrainerMessages.getGearRatio);
    }
    _sentErg = null;
  }

  /// Without gears of its own, the trainer feels one as a change of grade: half
  /// a percent per step of Zwift's gears.
  static const double _gradePerGearStep = 50;
  static final double _logGearStep = math.log(_zwiftGears.last / _zwiftGears.first) / (_zwiftGears.length - 1);

  int get _gearedGrade {
    final neutral = gearRatios.value[neutralGear - 1];
    final steps = math.log(_wantedRatio / neutral) / _logGearStep;
    return (_simGradeN.value + steps * _gradePerGearStep).round().clamp(-4000, 4000);
  }

  Future<void> _syncFtms() async {
    if (_ftmsControlPoint == null) return;
    final simulation = (_wind, _gearedGrade, _crr, _cw);
    if (_sentErg == null && simulation == _sentSimulation) return;
    final d = ByteData(7)
      ..setUint8(0, 0x11)
      ..setInt16(1, simulation.$1, Endian.little)
      ..setInt16(3, simulation.$2, Endian.little)
      ..setUint8(5, simulation.$3)
      ..setUint8(6, simulation.$4);
    await _ftmsCommand(d.buffer.asUint8List());
    _sentSimulation = simulation;
    _sentErg = null;
    _recordWrite('sim', ok: true);
  }

  // --- FTMS control point ----------------------------------------------------

  static const _ftmsResponseTimeout = Duration(milliseconds: 2500);
  static const _resultSuccess = 0x01;
  static const _resultNotPermitted = 0x05;

  bool _ftmsControlGranted = false;
  ({int op, Completer<int> result})? _pendingFtms;

  void _onControlPointResponse(List<int> bytes) {
    final pending = _pendingFtms;
    if (bytes.length < 3 || bytes[0] != 0x80 || pending == null || bytes[1] != pending.op) return;
    _pendingFtms = null;
    pending.result.complete(bytes[2]);
  }

  /// Writes one command and waits for its answer. A trainer that never answers
  /// is taken at its word that the write arrived.
  Future<int> _writeFtms(List<int> command) async {
    if (_disposed) throw StateError('The trainer is gone');
    final result = Completer<int>();
    _pendingFtms = (op: command.first, result: result);
    final target = _ftmsControlPoint!;
    await transport.write(target.service, FITNESS_MACHINE_CONTROL_POINT_UUID, Uint8List.fromList(command));
    return result.future.timeout(_ftmsResponseTimeout, onTimeout: () => _resultSuccess);
  }

  Future<void> _ftmsCommand(List<int> command) async {
    for (var attempt = 0; ; attempt++) {
      if (!_ftmsControlGranted) {
        _ftmsControlGranted = await _writeFtms(const [0x00]) == _resultSuccess;
        // Start or resume. Some trainers ignore targets before it, others
        // refuse it and work all the same.
        await _writeFtms(const [0x07]);
      }
      final result = await _writeFtms(command);
      if (result == _resultSuccess) return;
      if (result != _resultNotPermitted || attempt > 0) {
        throw StateError('FTMS command 0x${command.first.toRadixString(16)} refused with result $result');
      }
      _ftmsControlGranted = false;
    }
  }

  // ===========================================================================
  // The trainer the app sees
  // ===========================================================================

  @override
  List<String> get serviceUUIDs => const [FITNESS_MACHINE_SERVICE_UUID, CYCLING_POWER_SERVICE_UUID];

  @override
  List<String> get advertiseServiceUUIDs => serviceUUIDs;

  @override
  List<BleCharacteristic> getCharacteristics(String serviceUUID) => switch (BleUuidParser.string(serviceUUID).toLowerCase()) {
    FITNESS_MACHINE_SERVICE_UUID => [
      BleCharacteristic(FITNESS_MACHINE_FEATURE_UUID, [CharacteristicProperty.read], []),
      BleCharacteristic(INDOOR_BIKE_DATA_UUID, [CharacteristicProperty.notify], []),
      BleCharacteristic(TRAINING_STATUS_UUID, [CharacteristicProperty.read, CharacteristicProperty.notify], []),
      BleCharacteristic(SUPPORTED_INCLINATION_RANGE_UUID, [CharacteristicProperty.read], []),
      BleCharacteristic(SUPPORTED_POWER_RANGE_UUID, [CharacteristicProperty.read], []),
      BleCharacteristic(FITNESS_MACHINE_CONTROL_POINT_UUID, [
        CharacteristicProperty.write,
        CharacteristicProperty.indicate,
      ], []),
      BleCharacteristic(FITNESS_MACHINE_STATUS_UUID, [CharacteristicProperty.notify], []),
    ],
    CYCLING_POWER_SERVICE_UUID => [
      BleCharacteristic(CYCLING_POWER_MEASUREMENT_UUID, [CharacteristicProperty.notify], []),
      BleCharacteristic(CYCLING_POWER_FEATURE_UUID, [CharacteristicProperty.read], []),
      BleCharacteristic(_SENSOR_LOCATION_UUID, [CharacteristicProperty.read], []),
    ],
    _ => const [],
  };

  @override
  Future<Uint8List>? onReadRequest(String characteristicUUID) {
    final List<int>? value = switch (characteristicUUID.toLowerCase()) {
      // Cadence, heart rate and power; target inclination, power and bike
      // simulation.
      FITNESS_MACHINE_FEATURE_UUID => const [0x02, 0x44, 0x00, 0x00, 0x0A, 0x20, 0x00, 0x00],
      TRAINING_STATUS_UUID => const [0x00, 0x01],
      // -20 % to 20 % in steps of 0.1 %.
      SUPPORTED_INCLINATION_RANGE_UUID => const [0x38, 0xFF, 0xC8, 0x00, 0x01, 0x00],
      // The trainer's own, else 0 to 2000 W in steps of 1 W.
      SUPPORTED_POWER_RANGE_UUID => _trainerPowerRange ?? const [0x00, 0x00, 0xD0, 0x07, 0x01, 0x00],
      // Crank revolution data.
      CYCLING_POWER_FEATURE_UUID => const [0x08, 0x00, 0x00, 0x00],
      // Rear hub.
      _SENSOR_LOCATION_UUID => const [0x0D],
      _ => null,
    };
    return value == null ? null : Future.value(Uint8List.fromList(value));
  }

  /// A write from the app: only the FTMS control point takes any.
  @override
  void onWriteRequest(String characteristicUUID, List<int> characteristicData) {
    if (characteristicUUID.toLowerCase() != FITNESS_MACHINE_CONTROL_POINT_UUID || characteristicData.isEmpty) return;
    final op = characteristicData.first;
    final (:result, :status) = _onAppCommand(op, ByteData.sublistView(Uint8List.fromList(characteristicData), 1));
    sendCharacteristicNotification(FITNESS_MACHINE_CONTROL_POINT_UUID, [0x80, op, result]);
    if (status != null) sendCharacteristicNotification(FITNESS_MACHINE_STATUS_UUID, status);
  }

  ({int result, List<int>? status}) _onAppCommand(int op, ByteData args) {
    const ok = _resultSuccess;
    const invalid = (result: 0x03, status: null);
    List<int> raw(int length) => args.buffer.asUint8List(args.offsetInBytes, length);

    switch (op) {
      case 0x00: // Request control
        return (result: ok, status: null);
      case 0x01: // Reset
        if (!_manualErg) exitErgMode();
        _intensity = 1;
        return (result: ok, status: const [0x01]);
      case 0x03: // Target inclination, 0.1 %
        if (args.lengthInBytes < 2) return invalid;
        _onAppGrade(args.getInt16(0, Endian.little) * 10);
        return (result: ok, status: [0x06, ...raw(2)]);
      case 0x05: // Target power
        if (args.lengthInBytes < 2) return invalid;
        if (supportedControlProtocols.isEmpty && connectedDeviceServices.isNotEmpty) {
          return (result: 0x04, status: null);
        }
        _appErgW = args.getInt16(0, Endian.little);
        _enterAppErg();
        return (result: ok, status: [0x08, ...raw(2)]);
      case 0x07: // Start or resume
        return (result: ok, status: const [0x04]);
      case 0x08: // Stop or pause
        return (result: ok, status: [0x02, args.lengthInBytes > 0 ? args.getUint8(0) : 0x01]);
      case 0x11: // Bike simulation
        if (args.lengthInBytes < 6) return invalid;
        _wind = args.getInt16(0, Endian.little);
        _crr = args.getUint8(4);
        _cw = args.getUint8(5);
        _onAppGrade(args.getInt16(2, Endian.little));
        return (result: ok, status: [0x12, ...raw(6)]);
      default:
        return (result: 0x02, status: null);
    }
  }

  void _onAppGrade(int grade001Pct) {
    _appGradeN.value = grade001Pct;
    // The rider's own ERG hold runs on; the grade is there when it ends.
    if (!_manualErg) {
      exitErgMode();
      trainerMode.value = TrainerMode.simModeVirtualShifting;
    }
    _followAppGrade();
    _requestSync();
  }

  @override
  void onEnableNotificationRequest(String characteristicUUID) => _notifyApp();

  int _crankRevs = 0;
  int _crankEventTime = 0;
  double _crankPhase = 0;

  /// Turns the cadence back into the revolution counter Cycling Power reports.
  void _advanceCranks() {
    final rpm = cadenceRpm.value ?? 0;
    _crankPhase = rpm <= 0 ? 0 : _crankPhase + rpm / 60;
    while (_crankPhase >= 1) {
      _crankPhase -= 1;
      final next = advanceCrankCounter(crankRevs: _crankRevs, eventTime1024: _crankEventTime, rpm: rpm);
      _crankRevs = next.crankRevs;
      _crankEventTime = next.eventTime1024;
    }
  }

  void _notifyApp() {
    if (transporter == null || powerW.value == null) return;
    sendCharacteristicNotification(
      INDOOR_BIKE_DATA_UUID,
      IndoorBikeData(
        speedKph: speedKph.value,
        cadenceRpm: cadenceRpm.value,
        powerW: powerW.value,
        heartRateBpm: heartRateBpm.value,
      ).encode(),
    );
    sendCharacteristicNotification(
      CYCLING_POWER_MEASUREMENT_UUID,
      buildCyclingPowerMeasurement(powerW.value!, crankRevs: _crankRevs, eventTime1024: _crankEventTime),
    );
  }

  @override
  void dispose() {
    if (_disposed) return;
    if (_running) _releaseVirtualGear();
    _disposed = true;
    _running = false;
    _ticker?.cancel();
    _stopLowCadenceTimer();
    // Lets go of a command still waiting for its answer.
    _pendingFtms?.result.complete(_resultSuccess);
    _pendingFtms = null;
    super.dispose();
  }
}

/// Where a measurement comes from, best first.
enum _Source { ftms, cyclingPower, speedCadence, zwift }

enum _Handshake {
  notStarted('not-started'),
  pending('pending'),
  done('ok'),
  failed('failed');

  const _Handshake(this.label);
  final String label;
}

/// Outcome of the most recent control write sent upstream to the trainer.
class ControlWriteResult {
  final DateTime at;
  final bool ok;
  final String op;
  const ControlWriteResult({required this.at, required this.ok, required this.op});
}

/// How the gear echo watchdog resolved, once a trainer has ignored enough
/// native gear commands — see [FitnessBikeDefinition.gearEchoVerdict].
enum ZwiftGearEchoVerdict {
  /// Delivery moved to FTMS automatically.
  fellBackToFtms,

  /// The trainer has no FTMS Control Point; the native path stays.
  noFtmsToFallBackTo,

  /// The rider forced a protocol; that choice is kept.
  riderOverrideKept,
}

enum FrontRing { small, large }

/// Where the rider's real chain sits on the trainer, when it is far enough off
/// the middle to hurt virtual shifting.
enum ChainPositionHint { none, veryBigGear, verySmallGear }

/// What the trainer was doing (ERG and its target, or a grade), to hand back
/// after a calibration run.
class TrainerControlSnapshot {
  const TrainerControlSnapshot({
    this.mode = TrainerMode.simMode,
    this.manualErg = false,
    this.ergTarget,
    this.grade001Pct = 0,
  });

  final TrainerMode mode;
  final bool manualErg;
  final int? ergTarget;
  final int grade001Pct;
}

enum TrainerMode { ergMode, simMode, simModeVirtualShifting }

enum VirtualShiftingMode { targetPower, trackResistance, basicResistance }

/// The wire a trainer's control commands are delivered over.
enum TrainerControlProtocol { ftms, fec, zwiftHub, wahooCps }
