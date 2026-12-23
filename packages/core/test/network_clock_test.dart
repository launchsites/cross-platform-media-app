import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:studio_core/studio_core.dart';
import 'package:test/test.dart';

void timestamp(Uint8List packet, int at, DateTime value) {
  final micros = value.toUtc().microsecondsSinceEpoch;
  final data = ByteData.sublistView(packet);
  data.setUint32(at, (micros ~/ 1000000 + 2208988800) % 4294967296, Endian.big);
  data.setUint32(
    at + 4,
    ((micros % 1000000) * 4294967296) ~/ 1000000,
    Endian.big,
  );
}

Uint8List replyTo(
  Datagram request, {
  int mode = 4,
  int leap = 0,
  int stratum = 2,
  Duration serverOffset = const Duration(milliseconds: 250),
}) {
  final reply = Uint8List(48);
  reply[0] = (leap << 6) | (4 << 3) | mode;
  reply[1] = stratum;
  reply[3] = 236;
  reply.setRange(24, 32, request.data, 40);
  final now = DateTime.now().toUtc().add(serverOffset);
  timestamp(reply, 16, now.subtract(const Duration(minutes: 1)));
  timestamp(reply, 32, now);
  timestamp(reply, 40, now);
  return reply;
}

Future<RawDatagramSocket> serve(
  void Function(Datagram, RawDatagramSocket) respond,
) async {
  final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  socket.listen((event) {
    if (event == RawSocketEvent.read) {
      Datagram? packet;
      while ((packet = socket.receive()) != null) {
        respond(packet!, socket);
      }
    }
  });
  return socket;
}

void main() {
  test('default clock quality limits are inclusive and reject stale data', () {
    final now = DateTime.utc(2026);
    NetworkClockMeasurement sample(int roundTripMs, int uncertaintyMs) =>
        NetworkClockMeasurement(
          estimatedOffset: Duration.zero,
          roundTripDelay: Duration(milliseconds: roundTripMs),
          uncertainty: Duration(milliseconds: uncertaintyMs),
          measuredUtc: now,
          clientTransmitUtc: now.subtract(Duration(milliseconds: roundTripMs)),
          serverReceiveUtc: now,
          serverTransmitUtc: now,
          clientReceiveUtc: now,
          serverAddress: '127.0.0.1',
          serverPort: 123,
          stratum: 2,
          version: 4,
        );
    final edge = sample(250, 100);
    expect(edge.isUsable(now: now), isTrue);
    expect(sample(251, 100).isUsable(now: now), isFalse);
    expect(sample(250, 101).isUsable(now: now), isFalse);
    expect(edge.isUsable(now: now.add(const Duration(minutes: 10))), isTrue);
    expect(edge.isUsable(now: now.add(const Duration(minutes: 11))), isFalse);
  });

  test(
    'loopback exchange measures a known clock offset with four timestamps',
    () async {
      final server = await serve((request, socket) {
        expect(request.data[0], 0x23);
        expect(request.data.length, 48);
        socket.send(replyTo(request), request.address, request.port);
      });
      try {
        final measurement = await const NetworkClockProbe().measure(
          '127.0.0.1',
          port: server.port,
        );
        expect(
          (measurement.estimatedOffset - const Duration(milliseconds: 250))
              .inMicroseconds
              .abs(),
          lessThanOrEqualTo(measurement.uncertainty.inMicroseconds + 5000),
        );
        expect(measurement.roundTripDelay.isNegative, isFalse);
        expect(measurement.stratum, 2);
        expect(measurement.version, 4);
        expect(measurement.authenticated, isFalse);
        expect(measurement.provenance, contains('unauthenticated'));
        expect(measurement.serverReceiveUtc, measurement.serverTransmitUtc);
        // A real loopback exchange can be slow on an emulated or busy host.
        expect(
          measurement.isUsable(now: measurement.measuredUtc),
          measurement.roundTripDelay <= const Duration(milliseconds: 250) &&
              measurement.uncertainty <= const Duration(milliseconds: 100),
        );
        expect(
          measurement.isUsable(
            now: measurement.measuredUtc.add(const Duration(hours: 1)),
          ),
          isFalse,
        );
        expect(measurement.toJson()['authenticated'], isFalse);
      } finally {
        server.close();
      }
    },
  );
  for (final kind in [
    'origin',
    'mode',
    'leap',
    'stratum',
    'timestamp',
    'short',
    'version',
  ]) {
    test(
      'rejects invalid $kind responses without accepting invented clock progress',
      () async {
        final server = await serve((request, socket) {
          var reply = replyTo(
            request,
            mode: kind == 'mode' ? 3 : 4,
            leap: kind == 'leap' ? 3 : 0,
            stratum: kind == 'stratum' ? 0 : 2,
          );
          if (kind == 'origin') reply[24] ^= 1;
          if (kind == 'timestamp') reply.fillRange(32, 48, 0);
          if (kind == 'short') reply = Uint8List(12);
          if (kind == 'version') reply[0] = (2 << 3) | 4;
          socket.send(reply, request.address, request.port);
        });
        try {
          await expectLater(
            const NetworkClockProbe().measure('127.0.0.1', port: server.port),
            throwsA(isA<ClockProbeFailure>()),
          );
        } finally {
          server.close();
        }
      },
    );
  }
  test('timeout closes an unanswered request and never polls again', () async {
    var requests = 0;
    final server = await serve((_, __) {
      requests++;
    });
    try {
      await expectLater(
        const NetworkClockProbe().measure(
          '127.0.0.1',
          port: server.port,
          timeout: const Duration(milliseconds: 40),
        ),
        throwsA(
          isA<ClockProbeFailure>().having((e) => e.code, 'code', 'timeout'),
        ),
      );
      expect(requests, 1);
    } finally {
      server.close();
    }
  });
  test('user cancellation terminates a pending socket observation', () async {
    final cancellation = ClockProbeCancellation();
    final server = await serve((_, __) {
      cancellation.cancel();
    });
    try {
      await expectLater(
        const NetworkClockProbe().measure(
          '127.0.0.1',
          port: server.port,
          cancellation: cancellation,
        ),
        throwsA(isA<ClockProbeCancelled>()),
      );
    } finally {
      server.close();
    }
  });
  test(
    'pre-cancelled or invalid configuration performs no network request',
    () async {
      final cancellation = ClockProbeCancellation()..cancel();
      await expectLater(
        const NetworkClockProbe().measure(
          '127.0.0.1',
          cancellation: cancellation,
        ),
        throwsA(isA<ClockProbeCancelled>()),
      );
      await expectLater(
        const NetworkClockProbe().measure('https://user:password@example.com'),
        throwsArgumentError,
      );
      await expectLater(
        const NetworkClockProbe().measure('localhost', timeout: Duration.zero),
        throwsArgumentError,
      );
    },
  );
}
