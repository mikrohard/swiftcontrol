import 'dart:typed_data';

/// FTMS Indoor Bike Data (Bluetooth SIG 0x2AD2).
class IndoorBikeData {
  const IndoorBikeData({this.speedKph, this.cadenceRpm, this.powerW, this.heartRateBpm});

  final double? speedKph;
  final int? cadenceRpm;
  final int? powerW;
  final int? heartRateBpm;

  static IndoorBikeData? parse(List<int> bytes) {
    if (bytes.length < 2) return null;
    final d = ByteData.sublistView(Uint8List.fromList(bytes));
    final flags = d.getUint16(0, Endian.little);
    var o = 2;

    /// The offset of the next field when it is present and complete.
    int? field(bool present, int size) {
      if (!present || o + size > d.lengthInBytes) return null;
      final at = o;
      o += size;
      return at;
    }

    bool bit(int n) => flags & (1 << n) != 0;

    final speed = field(!bit(0), 2); // bit 0 is "more data": set means no speed
    field(bit(1), 2); // average speed
    final cadence = field(bit(2), 2);
    field(bit(3), 2); // average cadence
    field(bit(4), 3); // total distance
    field(bit(5), 2); // resistance level
    final power = field(bit(6), 2);
    field(bit(7), 2); // average power
    field(bit(8), 5); // expended energy
    final heartRate = field(bit(9), 1);

    return IndoorBikeData(
      speedKph: speed == null ? null : d.getUint16(speed, Endian.little) / 100,
      cadenceRpm: cadence == null ? null : (d.getUint16(cadence, Endian.little) / 2).round(),
      powerW: power == null ? null : d.getInt16(power, Endian.little),
      heartRateBpm: heartRate == null ? null : d.getUint8(heartRate),
    );
  }

  Uint8List encode() {
    final hr = heartRateBpm;
    final d = ByteData(hr == null ? 8 : 9)
      ..setUint16(0, 0x44 | (hr == null ? 0 : 0x200), Endian.little)
      ..setUint16(2, ((speedKph ?? 0) * 100).round().clamp(0, 0xFFFF), Endian.little)
      ..setUint16(4, ((cadenceRpm ?? 0) * 2).clamp(0, 0xFFFF), Endian.little)
      ..setInt16(6, (powerW ?? 0).clamp(-32768, 32767), Endian.little);
    if (hr != null) d.setUint8(8, hr.clamp(0, 255));
    return d.buffer.asUint8List();
  }
}
