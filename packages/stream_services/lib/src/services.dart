part of 'client.dart';

extension StreamServiceOperations on StreamServiceClient {
  ServiceAccount _signedIn() {
    _ready();
    final result = account;
    if (result == null)
      throw const StreamServiceException(
        'notConnected',
        'Connect your streaming account first.',
      );
    return result;
  }

  Future<List<ServiceBroadcast>> broadcasts({
    ServiceCancellation? cancellation,
  }) async {
    final user = _signedIn();
    if (config.platform == StreamPlatform.twitch) {
      final channels = await _authorized(
        'GET',
        _twitch('channels', {'broadcaster_id': user.id}),
        cancellation: cancellation,
      );
      final channel = _items(channels.data, 'data').single;
      final streams = await _authorized(
        'GET',
        _twitch('streams', {'user_id': user.id}),
        cancellation: cancellation,
      );
      return [
        ServiceBroadcast(
          id: user.id,
          title: _safeString(channel['title'], 256, allowEmpty: true),
          active: _items(streams.data, 'data').isNotEmpty,
          liveChatId: user.login,
        ),
      ];
    }
    final result = <ServiceBroadcast>[];
    String? cursor;
    final seen = <String>{};
    for (var page = 0; page < 20; page++) {
      final response = await _authorized(
        'GET',
        _youtube('liveBroadcasts', {
          'part': 'id,snippet,contentDetails,status',
          'mine': 'true',
          'broadcastType': 'all',
          'maxResults': '50',
          if (cursor != null) 'pageToken': cursor,
        }),
        cancellation: cancellation,
      );
      for (final item in _items(response.data)) {
        final snippet = _map(item['snippet']), status = _map(item['status']);
        if (snippet['channelId'] != user.id)
          throw const StreamServiceException(
            'identityChanged',
            'The service returned a broadcast from another channel.',
          );
        result.add(
          ServiceBroadcast(
            id: _safeString(item['id'], 256),
            title: _safeString(snippet['title'], 256, allowEmpty: true),
            active: {
              'live',
              'testing',
              'liveStarting',
              'testStarting',
            }.contains(status['lifeCycleStatus']),
            liveChatId: snippet['liveChatId'] == null
                ? null
                : _safeString(snippet['liveChatId'], 512),
            boundStreamId: _map(item['contentDetails'])['boundStreamId'] == null
                ? null
                : _safeString(
                    _map(item['contentDetails'])['boundStreamId'],
                    256,
                  ),
            scheduledStartUtc: snippet['scheduledStartTime'] is String
                ? DateTime.tryParse(
                    snippet['scheduledStartTime'] as String,
                  )?.toUtc()
                : null,
          ),
        );
      }
      final next = response.data['nextPageToken'];
      if (next == null || next == '') return List.unmodifiable(result);
      cursor = _safeString(next, 4096);
      if (!seen.add(cursor))
        throw const StreamServiceException(
          'invalidResponse',
          'The service repeated a broadcast page. Try again later.',
        );
    }
    throw const StreamServiceException(
      'tooManyBroadcasts',
      'This channel has too many broadcasts to list in one operation. Select your broadcast in YouTube Studio.',
    );
  }

  Future<void> updateTitle(
    String title, {
    String? broadcastId,
    ServiceCancellation? cancellation,
  }) async {
    final user = _signedIn();
    if (!config.manageBroadcasts)
      throw const StreamServiceException(
        'featureDisabled',
        'Enable account permission to manage stream titles first.',
      );
    final maximum = config.platform == StreamPlatform.twitch ? 140 : 100;
    if (title.trim().isEmpty ||
        title.runes.length > maximum ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(title)) {
      throw ArgumentError(
        'Enter a stream title between 1 and $maximum characters.',
      );
    }
    if (config.platform == StreamPlatform.twitch) {
      _scope('channel:manage:broadcast');
      if (broadcastId != null && broadcastId != user.id)
        throw ArgumentError('Select your own connected channel.');
      await _authorized(
        'PATCH',
        _twitch('channels', {'broadcaster_id': user.id}),
        body: {'title': title},
        cancellation: cancellation,
      );
      return;
    }
    _scope('https://www.googleapis.com/auth/youtube.force-ssl');
    final id = _selectedId(broadcastId);
    // Updating the entire snippet without preserving other writable properties
    // would erase the description/tags. Read them before the official update.
    final response = await _authorized(
      'GET',
      _youtube('videos', {'part': 'snippet', 'id': id}),
      cancellation: cancellation,
    );
    final items = _items(response.data);
    if (items.length != 1)
      throw const StreamServiceException(
        'notFound',
        'The selected broadcast is no longer available.',
      );
    final snippet = _map(items.single['snippet']);
    if (snippet['channelId'] != user.id)
      throw const StreamServiceException(
        'permissionDenied',
        'Select a broadcast owned by your connected channel.',
      );
    final update = <String, Object?>{
      for (final key in [
        'description',
        'tags',
        'categoryId',
        'defaultLanguage',
        'defaultAudioLanguage',
      ])
        if (snippet.containsKey(key)) key: snippet[key],
      'title': title,
    };
    if (update['categoryId'] is! String)
      throw const StreamServiceException(
        'invalidResponse',
        'The broadcast category could not be preserved. Change its title in YouTube Studio.',
      );
    await _authorized(
      'PUT',
      _youtube('videos', {'part': 'snippet'}),
      body: {'id': id, 'snippet': update},
      cancellation: cancellation,
    );
  }

  Future<StreamingEligibility> checkEligibility({
    ServiceCancellation? cancellation,
  }) async {
    _signedIn();
    if (config.platform == StreamPlatform.twitch) {
      if (!config.readStreamKey)
        return const StreamingEligibility(
          StreamingEligibilityState.unknown,
          'Account connected. Streaming eligibility is checked by Twitch when you request a stream key or begin streaming.',
        );
      await ingest(cancellation: cancellation);
      return const StreamingEligibility(
        StreamingEligibilityState.available,
        'Twitch provided a stream key. Actual streaming still depends on account and network conditions.',
      );
    }
    final available = await broadcasts(cancellation: cancellation);
    return available.any((b) => b.active || b.boundStreamId != null)
        ? const StreamingEligibility(
            StreamingEligibilityState.available,
            'A configured broadcast is available. YouTube still controls whether it can go live.',
          )
        : const StreamingEligibility(
            StreamingEligibilityState.needsSetup,
            'Create a broadcast and connect a stream in YouTube Studio, then refresh this list.',
          );
  }

  /// Retrieve the existing authorized ingest secret. Never creates a broadcast,
  /// changes privacy, or starts/transitions a livestream automatically.
  Future<ServiceIngest> ingest({
    String? broadcastId,
    ServiceCancellation? cancellation,
  }) async {
    final user = _signedIn();
    if (!config.readStreamKey)
      throw const StreamServiceException(
        'featureDisabled',
        'Enable stream-key access explicitly before connecting a streaming destination.',
      );
    if (config.platform == StreamPlatform.twitch) {
      _scope('channel:read:stream_key');
      final response = await _authorized(
        'GET',
        _twitch('streams/key', {'broadcaster_id': user.id}),
        cancellation: cancellation,
      );
      return ServiceIngest(
        streamKey: _safeString(
          _items(response.data, 'data').single['stream_key'],
          8192,
        ),
      );
    }
    final id = _selectedId(broadcastId);
    final response = await _authorized(
      'GET',
      _youtube('liveBroadcasts', {
        'part': 'id,snippet,contentDetails',
        'id': id,
      }),
      cancellation: cancellation,
    );
    final items = _items(response.data);
    if (items.length != 1)
      throw const StreamServiceException(
        'notFound',
        'The selected broadcast is no longer available.',
      );
    if (_map(items.single['snippet'])['channelId'] != user.id)
      throw const StreamServiceException(
        'permissionDenied',
        'Select a broadcast owned by your connected channel.',
      );
    final bound = _map(items.single['contentDetails'])['boundStreamId'];
    if (bound == null || bound == '')
      throw const StreamServiceException(
        'streamSetupRequired',
        'Connect a stream to this broadcast in YouTube Studio first.',
      );
    final stream = await _authorized(
      'GET',
      _youtube('liveStreams', {
        'part': 'id,snippet,cdn,status',
        'id': _safeString(bound, 256),
      }),
      cancellation: cancellation,
    );
    final streamItems = _items(stream.data);
    if (streamItems.length != 1 ||
        _map(streamItems.single['snippet'])['channelId'] != user.id)
      throw const StreamServiceException(
        'permissionDenied',
        'This stream is unavailable for the connected channel.',
      );
    final details = _map(_map(streamItems.single['cdn'])['ingestionInfo']);
    final endpoint = Uri.tryParse(
      _safeString(details['rtmpsIngestionAddress'], 2048),
    );
    if (endpoint == null ||
        endpoint.scheme != 'rtmps' ||
        endpoint.host.isEmpty ||
        endpoint.userInfo.isNotEmpty ||
        endpoint.hasQuery ||
        endpoint.hasFragment) {
      throw const StreamServiceException(
        'secureIngestUnavailable',
        'This broadcast did not provide a secure RTMPS destination. Check its stream settings in YouTube Studio.',
      );
    }
    return ServiceIngest(
      streamKey: _safeString(details['streamName'], 8192),
      rtmpsEndpoint: endpoint,
    );
  }

  Future<OverlayCounters> counters({
    String? broadcastId,
    ServiceCancellation? cancellation,
  }) async {
    final user = _signedIn();
    int? subscribers, viewers;
    var hidden = false;
    if (config.platform == StreamPlatform.twitch) {
      if (config.readSubscribers) {
        _scope('channel:read:subscriptions');
        final response = await _authorized(
          'GET',
          _twitch('subscriptions', {'broadcaster_id': user.id, 'first': '1'}),
          cancellation: cancellation,
        );
        subscribers = _count(response.data['total']);
      }
      final response = await _authorized(
        'GET',
        _twitch('streams', {'user_id': user.id}),
        cancellation: cancellation,
      );
      final streams = _items(response.data, 'data');
      viewers = streams.isEmpty ? 0 : _count(streams.single['viewer_count']);
    } else {
      if (config.readSubscribers) {
        final response = await _authorized(
          'GET',
          _youtube('channels', {'part': 'statistics', 'mine': 'true'}),
          cancellation: cancellation,
        );
        final statistics = _map(_items(response.data).single['statistics']);
        hidden = statistics['hiddenSubscriberCount'] == true;
        subscribers = hidden ? null : _count(statistics['subscriberCount']);
      }
      if (broadcastId != null) {
        final response = await _authorized(
          'GET',
          _youtube('videos', {
            'part': 'snippet,liveStreamingDetails',
            'id': _selectedId(broadcastId),
          }),
          cancellation: cancellation,
        );
        final items = _items(response.data);
        if (items.length != 1 ||
            _map(items.single['snippet'])['channelId'] != user.id)
          throw const StreamServiceException(
            'notFound',
            'The selected broadcast is unavailable for this channel.',
          );
        final details = items.single['liveStreamingDetails'];
        if (details != null)
          viewers = _count(_map(details)['concurrentViewers']);
      }
    }
    return OverlayCounters(
      measuredUtc: DateTime.now().toUtc(),
      subscriberCount: subscribers,
      viewerCount: viewers,
      subscriberCountRounded:
          config.platform == StreamPlatform.youtube && subscribers != null,
      subscriberCountHidden: hidden,
    );
  }
}

String _selectedId(String? value) {
  if (value == null || !RegExp(r'^[A-Za-z0-9_-]{1,256}$').hasMatch(value))
    throw ArgumentError('Select a broadcast first.');
  return value;
}

int? _count(Object? value) {
  if (value == null) return null;
  final parsed = value is int
      ? value
      : value is String
      ? int.tryParse(value)
      : null;
  if (parsed == null || parsed < 0 || parsed > 9007199254740991)
    throw const StreamServiceException(
      'invalidResponse',
      'The service returned an invalid counter.',
    );
  return parsed;
}
