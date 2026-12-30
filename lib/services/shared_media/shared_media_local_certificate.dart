import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

(Uint8List, Uint8List) generateLocalIdentityBytes() {
  final systemRandom = Random.secure();
  final seed = Uint8List.fromList(
    List.generate(32, (_) => systemRandom.nextInt(256)),
  );
  final random = FortunaRandom();
  try {
    random.seed(KeyParameter(seed));
  } finally {
    seed.fillRange(0, seed.length, 0);
  }
  final domain = ECDomainParameters('secp256r1');
  final generator = ECKeyGenerator()
    ..init(ParametersWithRandom(ECKeyGeneratorParameters(domain), random));
  final pair = generator.generateKeyPair();
  final private = pair.privateKey as ECPrivateKey;
  final public = pair.publicKey as ECPublicKey;
  final point = public.Q!.getEncoded(false);
  final ecdsa = _sequence([
    _oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]),
  ]);
  final ecAlgorithm = _sequence([
    _oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]),
    _oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]),
  ]);
  final name = _sequence([
    _tlv(
      0x31,
      _sequence([
        _oid([0x55, 0x04, 0x03]),
        _tlv(0x0c, 'Baka Local Media'.codeUnits),
      ]),
    ),
  ]);
  final now = DateTime.now().toUtc();
  final serial = random.nextBigInteger(128) + BigInt.one;
  final tbs = _sequence([
    _tlv(0xa0, _integer(BigInt.two)),
    _integer(serial),
    ecdsa,
    name,
    _sequence([
      _time(now.subtract(const Duration(minutes: 10))),
      _time(now.add(const Duration(days: 1))),
    ]),
    name,
    _sequence([
      ecAlgorithm,
      _tlv(0x03, [0, ...point]),
    ]),
    // Basic constraints (end entity), digital signature, TLS server auth.
    _tlv(
      0xa3,
      _sequence([
        _sequence([
          _oid([0x55, 0x1d, 0x13]),
          _tlv(0x01, [0xff]),
          _tlv(0x04, _sequence([])),
        ]),
        _sequence([
          _oid([0x55, 0x1d, 0x0f]),
          _tlv(0x01, [0xff]),
          _tlv(0x04, _tlv(0x03, [0x07, 0x80])),
        ]),
        _sequence([
          _oid([0x55, 0x1d, 0x25]),
          _tlv(
            0x04,
            _sequence([
              _oid([0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01]),
            ]),
          ),
        ]),
      ]),
    ),
  ]);
  final signer = ECDSASigner(SHA256Digest())
    ..init(true, ParametersWithRandom(PrivateKeyParameter(private), random));
  final sig = signer.generateSignature(tbs) as ECSignature;
  final verify = ECDSASigner(SHA256Digest())
    ..init(false, PublicKeyParameter(public));
  if (!verify.verifySignature(tbs, sig)) throw StateError('Identity signature');
  final certificate = _sequence([
    tbs,
    ecdsa,
    _tlv(0x03, [
      0,
      ..._sequence([_integer(sig.r), _integer(sig.s)]),
    ]),
  ]);

  final scalar = Uint8List(32);
  var d = private.d!;
  for (var i = 31; i >= 0; i--) {
    scalar[i] = (d & BigInt.from(255)).toInt();
    d >>= 8;
  }
  Uint8List? scalarDer, sec1;
  try {
    scalarDer = _tlv(0x04, scalar);
    sec1 = _sequence([
      _integer(BigInt.one),
      scalarDer,
      _tlv(0xa1, _tlv(0x03, [0, ...point])),
    ]);
    final pkcs8 = _sequence([
      _integer(BigInt.zero),
      ecAlgorithm,
      _tlv(0x04, sec1),
    ]);
    return (certificate, pkcs8);
  } finally {
    scalar.fillRange(0, scalar.length, 0);
    scalarDer?.fillRange(0, scalarDer.length, 0);
    sec1?.fillRange(0, sec1.length, 0);
  }
}

Uint8List _tlv(int tag, List<int> value) {
  final length = value.length;
  final longLength = <int>[];
  if (length >= 128) {
    for (var n = length; n > 0; n >>= 8) {
      longLength.insert(0, n & 255);
    }
  }
  return Uint8List.fromList([
    tag,
    if (length < 128) length else ...[0x80 | longLength.length, ...longLength],
    ...value,
  ]);
}

Uint8List _sequence(List<Uint8List> values) =>
    _tlv(0x30, [for (final value in values) ...value]);
Uint8List _oid(List<int> value) => _tlv(0x06, value);
Uint8List _integer(BigInt value) {
  final bytes = <int>[];
  do {
    bytes.insert(0, (value & BigInt.from(255)).toInt());
    value >>= 8;
  } while (value > BigInt.zero);
  if ((bytes.first & 128) != 0) bytes.insert(0, 0);
  return _tlv(0x02, bytes);
}

Uint8List _time(DateTime date) {
  String pad(int n, int width) => n.toString().padLeft(width, '0');
  final utc = date.year >= 1950 && date.year < 2050;
  final value =
      '${pad(utc ? date.year % 100 : date.year, utc ? 2 : 4)}'
      '${pad(date.month, 2)}${pad(date.day, 2)}${pad(date.hour, 2)}'
      '${pad(date.minute, 2)}${pad(date.second, 2)}Z';
  return _tlv(utc ? 0x17 : 0x18, value.codeUnits);
}
