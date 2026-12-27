import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:basic_utils/basic_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Per-installation identity. Only the public digest is advertised over DNS-SD.
/// The user checks it on the two screens before releasing the pairing PIN.
class AgentIdentity {
  final SecurityContext context;
  final String fingerprint;
  AgentIdentity._(this.context, this.fingerprint);

  String get comparisonCode => RegExp(r'.{4}')
      .allMatches(fingerprint.substring(0, 20))
      .map((m) => m[0]!.toUpperCase())
      .join(' ');

  static Future<AgentIdentity> load() async {
    const storage = FlutterSecureStorage();
    const key = 'agent_tls_identity_v1';
    var stored = await storage.read(key: key);
    if (stored == null) {
      stored = await Isolate.run(generate);
      await storage.write(key: key, value: stored);
    }
    return fromStored(stored!);
  }

  static String generate() {
    final pair = CryptoUtils.generateRSAKeyPair(keySize: 2048);
    final private = pair.privateKey as RSAPrivateKey;
    const name = '*.autonion.invalid';
    final csr = X509Utils.generateRsaCsrPem(
      {'CN': name},
      private,
      pair.publicKey as RSAPublicKey,
    );
    final cert = X509Utils.generateSelfSignedCertificate(
      private,
      csr,
      3650,
      sans: [name],
      cA: false,
      notBefore: DateTime.now().toUtc().subtract(const Duration(days: 1)),
    );
    return jsonEncode({
      'cert': cert,
      'key': CryptoUtils.encodeRSAPrivateKeyToPem(private),
    });
  }

  static AgentIdentity fromStored(String value) {
    final data = jsonDecode(value) as Map;
    final cert = data['cert'] as String;
    final context = SecurityContext()
      ..minimumTlsProtocolVersion = TlsProtocolVersion.tls1_2
      ..useCertificateChainBytes(utf8.encode(cert))
      ..usePrivateKeyBytes(utf8.encode(data['key'] as String));
    return AgentIdentity._(
      context,
      sha256.convert(CryptoUtils.getBytesFromPEMString(cert)).toString(),
    );
  }
}
