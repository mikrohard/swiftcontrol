import 'dart:typed_data';

import 'package:prop/utils/cps_measurement.dart' show crankCadenceRpm;

/// A parsed Cycling Speed and Cadence Measurement (Bluetooth SIG 0x2A5B).
class CscMeasurement {
  final int? cumWheelRevs;
  final int? lastWheelEventTime1024s;
  final int? cumCrankRevs;
  final int? lastCrankEventTime1024s;

  const CscMeasurement({
    this.cumWheelRevs,
    this.lastWheelEventTime1024s,
    this.cumCrankRevs,
    this.lastCrankEventTime1024s,
  });

  static CscMeasurement? parse(List<int> bytes) {
    if (bytes.isEmpty) return null;
    final d = ByteData.sublistView(Uint8List.fromList(bytes));
    final flags = d.getUint8(0);
    var o = 1;
    int? wheelRevs, wheelTime, crankRevs, crankTime;
    if (flags & 0x01 != 0) {
      if (d.lengthInBytes < o + 6) return null;
      wheelRevs = d.getUint32(o, Endian.little);
      wheelTime = d.getUint16(o + 4, Endian.little);
      o += 6;
    }
    if (flags & 0x02 != 0) {
      if (d.lengthInBytes < o + 4) return null;
      crankRevs = d.getUint16(o, Endian.little);
      crankTime = d.getUint16(o + 2, Endian.little);
    }
    return CscMeasurement(
      cumWheelRevs: wheelRevs,
      lastWheelEventTime1024s: wheelTime,
      cumCrankRevs: crankRevs,
      lastCrankEventTime1024s: crankTime,
    );
  }
}

/// Cadence in RPM derived from two consecutive CSC samples.
int? cscCadenceRpm(CscMeasurement prev, CscMeasurement cur) => crankCadenceRpm(
  prev.cumCrankRevs,
  prev.lastCrankEventTime1024s,
  cur.cumCrankRevs,
  cur.lastCrankEventTime1024s,
);

/// Bike speed in m/s derived from two consecutive CSC samples.
double? cscSpeedMps(CscMeasurement prev, CscMeasurement cur, {required double wheelCircumferenceMeters}) {
  final r0 = prev.cumWheelRevs, r1 = cur.cumWheelRevs;
  final t0 = prev.lastWheelEventTime1024s, t1 = cur.lastWheelEventTime1024s;
  if (r0 == null || r1 == null || t0 == null || t1 == null) return null;
  final dRevs = (r1 - r0) & 0xFFFFFFFF;
  final dTime = (t1 - t0) & 0xFFFF;
  if (dRevs == 0 || dTime == 0) return null;
  return dRevs * wheelCircumferenceMeters * 1024 / dTime;
}

/// Advances a crank counter by one revolution at [rpm]: its event time moves on
/// by how long that revolution takes. Unchanged while the cranks stand still.
({int crankRevs, int eventTime1024}) advanceCrankCounter({
  required int crankRevs,
  required int eventTime1024,
  required int rpm,
}) {
  if (rpm <= 0) return (crankRevs: crankRevs, eventTime1024: eventTime1024);
  return (
    crankRevs: (crankRevs + 1) & 0xFFFF,
    eventTime1024: (eventTime1024 + (60 * 1024 / rpm).round()) & 0xFFFF,
  );
}

/// Encodes a crank-only CSC Measurement frame.
List<int> buildCscMeasurement(int crankRevs, int eventTime1024) => [
  0x02,
  crankRevs & 0xFF,
  (crankRevs >> 8) & 0xFF,
  eventTime1024 & 0xFF,
  (eventTime1024 >> 8) & 0xFF,
];
