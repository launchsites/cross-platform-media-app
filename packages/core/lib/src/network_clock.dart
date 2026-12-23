import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// One explicit, read-only SNTP observation. It never sets a system clock and
/// never establishes frame-perfect synchronization or authenticates a server.
final class NetworkClockMeasurement {
  const NetworkClockMeasurement({
    required this.estimatedOffset,
    required this.roundTripDelay,
    required this.uncertainty,
    required this.measuredUtc,
    required this.clientTransmitUtc,
    required this.serverReceiveUtc,
    required this.serverTransmitUtc,
    required this.clientReceiveUtc,
    required this.serverAddress,
    required this.serverPort,
    required this.stratum,
    required this.version,
  });

  /// Add this estimate to the local UTC clock to approximate the server clock.
  final Duration estimatedOffset, roundTripDelay, uncertainty;
  final DateTime measuredUtc,
      clientTransmitUtc,
      serverReceiveUtc,
      serverTransmitUtc,
      clientReceiveUtc;
  final String serverAddress;
  final int serverPort, stratum, version;
  bool get authenticated => false;
  String get provenance =>
      'SNTP four-timestamp observation; user-selected server; unauthenticated';
  bool isUsable({
    DateTime? now,
    Duration maximumAge = const Duration(minutes: 10),
    Duration maximumRoundTrip = const Duration(milliseconds: 250),
    Duration maximumUncertainty = const Duration(milliseconds: 100),
  }) {
    if (maximumAge.isNegative ||
        maximumRoundTrip.isNegative ||
        maximumUncertainty.isNegative)
      throw ArgumentError('Clock quality limits must be nonnegative.');
    final age = (now ?? DateTime.now().toUtc()).toUtc().difference(measuredUtc);
    return !age.isNegative &&
        age <= maximumAge &&
        roundTripDelay <= maximumRoundTrip &&
        uncertainty <= maximumUncertainty;
  }

  Map<String, Object?> toJson() => {
    'schemaVersion': 1,
    'estimatedOffsetUs': estimatedOffset.inMicroseconds,
    'roundTripDelayUs': roundTripDelay.inMicroseconds,
    'estimatedUncertaintyUs': uncertainty.inMicroseconds,
    'measuredUtc': measuredUtc.toIso8601String(),
    'clientTransmitUtc': clientTransmitUtc.toIso8601String(),
    'serverReceiveUtc': serverReceiveUtc.toIso8601String(),
    'serverTransmitUtc': serverTransmitUtc.toIso8601String(),
    'clientReceiveUtc': clientReceiveUtc.toIso8601String(),
    'serverAddress': serverAddress,
    'serverPort': serverPort,
    'stratum': stratum,
    'version': version,
    'authenticated': false,
    'provenance': provenance,
  };
}

final class ClockProbeFailure implements Exception {
  const ClockProbeFailure(this.code, this.message);
  final String code, message;
  @override
  String toString() => message;
}

final class ClockProbeCancelled implements Exception {
  const ClockProbeCancelled();
  @override
  String toString() => 'Clock measurement cancelled.';
}

final class ClockProbeCancellation {
  bool _cancelled = false;
  final _changes = StreamController<void>.broadcast(sync: true);
  bool get isCancelled => _cancelled;
  Stream<void> get changes => _changes.stream;
  void cancel() {
    if (!_cancelled) {
      _cancelled = true;
      _changes.add(null);
      _changes.close();
    }
  }
}

/// Disabled by construction: no host, timer, DNS lookup or network operation is
/// created until an opted-in caller explicitly invokes [measure]. No retries or
/// scheduled polling are performed. RFC 4330 section 5 / RFC 5905 sections 7-8.
final class NetworkClockProbe {
  const NetworkClockProbe();
  Future<NetworkClockMeasurement> measure(
    String host, {
    int port = 123,
    Duration timeout = const Duration(seconds: 3),
    ClockProbeCancellation? cancellation,
  }) async {
    if (host.isEmpty ||
        host.length > 253 ||
        host.trim() != host ||
        host.contains(RegExp(r'[\s/\\@?#]')) ||
        port < 1 ||
        port > 65535 ||
        timeout <= Duration.zero ||
        timeout > const Duration(seconds: 30))
      throw ArgumentError(
        'Choose a server hostname/address, valid port, and timeout between 0 and 30 seconds.',
      );
    if (cancellation?.isCancelled ?? false) throw const ClockProbeCancelled();
    final result = Completer<NetworkClockMeasurement>();
    RawDatagramSocket? socket;
    StreamSubscription<RawSocketEvent>? events;
    StreamSubscription<void>? cancelEvents;
    void fail(Object error) {
      if (!result.isCompleted) result.completeError(error);
    }

    final timer = Timer(
      timeout,
      () => fail(
        const ClockProbeFailure(
          'timeout',
          'The clock server did not respond in time.',
        ),
      ),
    );
    cancelEvents = cancellation?.changes.listen(
      (_) => fail(const ClockProbeCancelled()),
    );
    if (cancellation?.isCancelled ?? false) fail(const ClockProbeCancelled());
    unawaited(() async {
      try {
        final literal = InternetAddress.tryParse(host);
        final addresses = literal == null
            ? await InternetAddress.lookup(host)
            : [literal];
        if (result.isCompleted) return;
        if (addresses.isEmpty)
          throw const ClockProbeFailure(
            'lookup',
            'The selected clock server could not be found.',
          );
        final address = addresses.first;
        final bound = await RawDatagramSocket.bind(
          address.type == InternetAddressType.IPv6
              ? InternetAddress.anyIPv6
              : InternetAddress.anyIPv4,
          0,
        );
        if (result.isCompleted) {
          bound.close();
          return;
        }
        socket = bound;
        bound.writeEventsEnabled = false;
        final request = Uint8List(48);
        request[0] = 0x23;
        request[2] = 6;
        request[3] = 236;
        // Prepare the nonce and listener before sampling either clock. Cold
        // starts can otherwise look like a wall-clock jump on slower hosts.
        final fraction = Random.secure().nextInt(256);
        final watch = Stopwatch();
        late final DateTime sentUtc;
        events = bound.listen(
          (event) {
            if (event == RawSocketEvent.read) {
              Datagram? datagram;
              while ((datagram = bound.receive()) != null) {
                if (result.isCompleted) break;
                final reply = datagram!;
                if (reply.address.address != address.address ||
                    reply.port != port)
                  continue;
                final receivedUtc = DateTime.now().toUtc();
                watch.stop();
                try {
                  result.complete(
                    _interpret(
                      request,
                      reply.data,
                      sentUtc,
                      receivedUtc,
                      watch.elapsed,
                      address.address,
                      port,
                    ),
                  );
                } catch (error) {
                  fail(error);
                }
              }
            } else if (event == RawSocketEvent.closed && !result.isCompleted) {
              fail(
                const ClockProbeFailure(
                  'closed',
                  'The clock connection closed before measurement completed.',
                ),
              );
            }
          },
          onError: (_) => fail(
            const ClockProbeFailure(
              'network',
              'The selected clock server could not be reached.',
            ),
          ),
        );
        watch.start();
        sentUtc = DateTime.now().toUtc();
        _writeTimestamp(request, 40, sentUtc);
        // Random sub-microsecond bits correlate replies without authenticating NTP.
        request[47] = fraction;
        if (bound.send(request, address, port) != request.length)
          throw const ClockProbeFailure(
            'send',
            'The clock request could not be sent.',
          );
      } catch (error) {
        fail(
          error is ClockProbeFailure
              ? error
              : const ClockProbeFailure(
                  'network',
                  'The selected clock server could not be reached.',
                ),
        );
      }
    }());
    try {
      return await result.future;
    } finally {
      timer.cancel();
      await cancelEvents?.cancel();
      await events?.cancel();
      socket?.close();
    }
  }
}

const _epochSeconds = 2208988800;
const _eraSeconds = 4294967296;
void _writeTimestamp(Uint8List packet, int offset, DateTime time) {
  final micros = time.toUtc().microsecondsSinceEpoch;
  final seconds = micros ~/ 1000000 + _epochSeconds;
  final fraction = ((micros % 1000000) * _eraSeconds) ~/ 1000000;
  final bytes = ByteData.sublistView(packet);
  bytes.setUint32(offset, seconds % _eraSeconds, Endian.big);
  bytes.setUint32(offset + 4, fraction, Endian.big);
}

DateTime _readTimestamp(Uint8List packet, int offset, DateTime anchor) {
  final bytes = ByteData.sublistView(packet);
  final seconds = bytes.getUint32(offset, Endian.big);
  final fraction = bytes.getUint32(offset + 4, Endian.big);
  if (seconds == 0 && fraction == 0)
    throw const ClockProbeFailure(
      'timestamp',
      'The clock server returned an unavailable timestamp.',
    );
  final near = anchor.microsecondsSinceEpoch ~/ 1000000 + _epochSeconds;
  final era = ((near - seconds) / _eraSeconds).round();
  final micros =
      (seconds + era * _eraSeconds - _epochSeconds) * 1000000 +
      ((fraction * 1000000) ~/ _eraSeconds);
  return DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true);
}

NetworkClockMeasurement _interpret(
  Uint8List request,
  Uint8List reply,
  DateTime sent,
  DateTime received,
  Duration elapsed,
  String address,
  int port,
) {
  if (reply.length != 48)
    throw const ClockProbeFailure(
      'packet',
      'The clock server returned an unsupported packet.',
    );
  final leap = reply[0] >> 6;
  final version = (reply[0] >> 3) & 7;
  final mode = reply[0] & 7;
  final stratum = reply[1];
  if (!{3, 4}.contains(version) ||
      mode != 4 ||
      leap == 3 ||
      stratum < 1 ||
      stratum > 15)
    throw const ClockProbeFailure(
      'server',
      'The selected clock server is not synchronized or returned an unsupported response.',
    );
  for (var index = 0; index < 8; index++) {
    if (reply[24 + index] != request[40 + index])
      throw const ClockProbeFailure(
        'origin',
        'The clock response did not match this request.',
      );
  }
  final localElapsed = received.difference(sent);
  if (localElapsed.isNegative ||
      (localElapsed - elapsed).inMicroseconds.abs() > 100000)
    throw const ClockProbeFailure(
      'localClockChanged',
      'The device clock changed during measurement. Try again.',
    );
  final t2 = _readTimestamp(reply, 32, sent);
  final t3 = _readTimestamp(reply, 40, sent);
  if (t3.isBefore(t2) ||
      t2.difference(sent).inDays.abs() > 1 ||
      t3.difference(sent).inDays.abs() > 1)
    throw const ClockProbeFailure(
      'timestamp',
      'The clock server returned inconsistent timestamps.',
    );
  final processing = t3.difference(t2).inMicroseconds;
  final delay = localElapsed.inMicroseconds - processing;
  if (delay < -1000 || delay > 30000000)
    throw const ClockProbeFailure(
      'delay',
      'The clock measurement had inconsistent network timing.',
    );
  final bytes = ByteData.sublistView(reply);
  final rootDelay = bytes.getInt32(4, Endian.big) / 65536;
  final rootDispersion = bytes.getUint32(8, Endian.big) / 65536;
  final precision = reply[3] > 127 ? reply[3] - 256 : reply[3];
  if (rootDelay.abs() > 10 ||
      rootDispersion > 10 ||
      precision < -40 ||
      precision > 0)
    throw const ClockProbeFailure(
      'precision',
      'The clock server did not provide a useful precision estimate.',
    );
  final offset =
      ((t2.difference(sent).inMicroseconds +
                  t3.difference(received).inMicroseconds) /
              2)
          .round();
  if (offset.abs() > 86400000000)
    throw const ClockProbeFailure(
      'offset',
      'The device and server clocks differ by more than one day. Check device time settings.',
    );
  final positiveDelay = max(0, delay);
  final uncertainty =
      (positiveDelay / 2 +
              rootDispersion * 1000000 +
              max(0, rootDelay) * 500000 +
              pow(2, precision) * 1000000 +
              1000)
          .ceil();
  return NetworkClockMeasurement(
    estimatedOffset: Duration(microseconds: offset),
    roundTripDelay: Duration(microseconds: positiveDelay),
    uncertainty: Duration(microseconds: uncertainty),
    measuredUtc: received,
    clientTransmitUtc: sent,
    serverReceiveUtc: t2,
    serverTransmitUtc: t3,
    clientReceiveUtc: received,
    serverAddress: address,
    serverPort: port,
    stratum: stratum,
    version: version,
  );
}
