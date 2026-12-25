import 'dart:typed_data';

/// A parsed Cycling Power Measurement notification (Bluetooth SIG 0x2A63).
class CpsMeasurement {
  final int powerWatts;
  final int? cumCrankRevs;
  final int? lastCrankEventTime1024s;
  final int? cumWheelRevs;
  final int? lastWheelEventTime2048s;

  const CpsMeasurement({
    required this.powerWatts,
    this.cumCrankRevs,
    this.lastCrankEventTime1024s,
    this.cumWheelRevs,
    this.lastWheelEventTime2048s,
  });

  static CpsMeasurement? parse(List<int> bytes) {
    if (bytes.length < 4) return null;
    final d = ByteData.sublistView(Uint8List.fromList(bytes));
    final flags = d.getUint16(0, Endian.little);
    var o = 4;
    if (flags & 0x01 != 0) o += 1; // pedal power balance
    if (flags & 0x04 != 0) o += 2; // accumulated torque
    int? wheelRevs, wheelTime, crankRevs, crankTime;
    if (flags & 0x10 != 0) {
      if (d.lengthInBytes < o + 6) return null;
      wheelRevs = d.getUint32(o, Endian.little);
      wheelTime = d.getUint16(o + 4, Endian.little);
      o += 6;
    }
    if (flags & 0x20 != 0) {
      if (d.lengthInBytes < o + 4) return null;
      crankRevs = d.getUint16(o, Endian.little);
      crankTime = d.getUint16(o + 2, Endian.little);
    }
    return CpsMeasurement(
      powerWatts: d.getInt16(2, Endian.little),
      cumCrankRevs: crankRevs,
      lastCrankEventTime1024s: crankTime,
      cumWheelRevs: wheelRevs,
      lastWheelEventTime2048s: wheelTime,
    );
  }
}

/// Cadence in RPM derived from two consecutive samples, or null when no new
/// crank event separates them. Both counters wrap at 16 bits.
int? cpsCadenceRpm(CpsMeasurement prev, CpsMeasurement cur) => crankCadenceRpm(
  prev.cumCrankRevs,
  prev.lastCrankEventTime1024s,
  cur.cumCrankRevs,
  cur.lastCrankEventTime1024s,
);

int? crankCadenceRpm(int? prevRevs, int? prevTime, int? revs, int? time) {
  if (prevRevs == null || prevTime == null || revs == null || time == null) return null;
  final dRevs = (revs - prevRevs) & 0xFFFF;
  final dTime = (time - prevTime) & 0xFFFF;
  if (dRevs == 0 || dTime == 0) return null;
  final rpm = dRevs * 60 * 1024 / dTime;
  return rpm > 250 ? null : rpm.round();
}

/// Encodes a Cycling Power Measurement frame.
List<int> buildCyclingPowerMeasurement(int watts, {int? crankRevs, int? eventTime1024}) {
  final hasCrank = crankRevs != null && eventTime1024 != null;
  final d = ByteData(hasCrank ? 8 : 4)
    ..setUint16(0, hasCrank ? 0x20 : 0, Endian.little)
    ..setInt16(2, watts.clamp(-32768, 32767), Endian.little);
  if (hasCrank) {
    d
      ..setUint16(4, crankRevs & 0xFFFF, Endian.little)
      ..setUint16(6, eventTime1024 & 0xFFFF, Endian.little);
  }
  return d.buffer.asUint8List();
}
