import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// A one-transfer TLS identity. All keys stay in process memory. No certificate
/// is installed, no personal certificate is read, and no paths enter the script.
class LanIdentity {
  LanIdentity._(this.context, this.fingerprint);
  final SecurityContext context;
  final String fingerprint;
  static const _script = r'''
$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
  $rsa = [System.Security.Cryptography.RSACng]::new(2048)
} else {
  $rsa = [System.Security.Cryptography.RSA]::Create()
  $rsa.KeySize = 2048
}
try {
  $req = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
     'CN=Studio Transfer', $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256,
     [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
  $now = [DateTimeOffset]::UtcNow
  $cert = $req.CreateSelfSigned($now.AddMinutes(-5), $now.AddDays(1))
  try {
    $pass = [Guid]::NewGuid().ToString('N')
    $bundle = $cert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx, $pass)
    [Console]::WriteLine([Convert]::ToBase64String($cert.RawData))
    [Console]::WriteLine($pass)
    [Console]::WriteLine([Convert]::ToBase64String($bundle))
  } finally { $cert.Dispose() }
} finally { $rsa.Dispose() }
''';

  static Future<LanIdentity> create({String? testShell}) async {
    final windows = Platform.environment['SystemRoot'];
    if (testShell == null &&
        (!Platform.isWindows || windows == null || !p.isAbsolute(windows))) {
      throw UnsupportedError('Windows required');
    }
    final shell =
        testShell ??
        p.join(
          windows!,
          'System32',
          'WindowsPowerShell',
          'v1.0',
          'powershell.exe',
        );
    final proc = await Process.start(shell, [
      '-NoLogo',
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      _script,
    ], runInShell: false);
    final ignore = proc.stderr.drain<void>();
    final output = proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .toList();
    await proc.stdin.close();
    final status = await proc.exitCode.timeout(
      const Duration(seconds: 20),
      onTimeout: () {
        proc.kill();
        return -1;
      },
    );
    await ignore;
    final lines = await output;
    if (status != 0 || lines.length != 3) {
      throw const FormatException('Cannot create a transfer identity.');
    }
    final cert = base64Decode(lines.first);
    final bundle = base64Decode(lines.last);
    final context = SecurityContext(withTrustedRoots: false);
    try {
      context.usePrivateKeyBytes(bundle, password: lines[1]);
      context.useCertificateChainBytes(bundle, password: lines[1]);
    } finally {
      bundle.fillRange(0, bundle.length, 0);
    }
    return LanIdentity._(
      context,
      sha256.convert(cert).toString().toUpperCase(),
    );
  }
}
