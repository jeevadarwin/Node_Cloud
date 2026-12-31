class TailcatPathInfo {
  final bool running;
  final String path; // 'direct' | 'relay' | 'offline'
  final int regionId;
  final String regionCode;

  const TailcatPathInfo({
    required this.running,
    required this.path,
    this.regionId = 0,
    this.regionCode = '',
  });

  String get displayLabel {
    if (!running || path == 'offline') return 'Offline';
    if (path == 'direct') return 'Direct P2P';
    if (regionCode.isNotEmpty) return 'Relay (${regionCode.toUpperCase()})';
    if (regionId > 0) return 'Relay (Region $regionId)';
    return 'Relay';
  }
}

abstract interface class TailcatForwarder {
  Future<int?> start(String address, int remotePort);
  Future<void> stop();
  Future<bool> reconnect();
  int get status;
  bool get available;
  Future<TailcatPathInfo> getPathInfo();
}

class NoopTailcatForwarder implements TailcatForwarder {
  @override
  bool get available => false;
  @override
  int get status => 0;
  @override
  Future<int?> start(String address, int remotePort) async => null;
  @override
  Future<void> stop() async {}
  @override
  Future<bool> reconnect() async => false;
  @override
  Future<TailcatPathInfo> getPathInfo() async =>
      const TailcatPathInfo(running: false, path: 'offline');
}

class MockTailcatForwarder implements TailcatForwarder {
  MockTailcatForwarder({
    this.port = 43123,
    this.mockPath = 'relay',
    this.mockRegionId = 0,
    this.mockRegionCode = '',
  });
  final int port;
  final String mockPath;
  final int mockRegionId;
  final String mockRegionCode;
  String address = '';
  int remotePort = 0;
  int starts = 0;
  int stops = 0;
  int reconnects = 0;
  bool running = false;
  @override
  bool get available => true;
  @override
  int get status => !running ? 0 : (mockPath == 'direct' ? 2 : 1);
  @override
  Future<int?> start(String address, int remotePort) async {
    this.address = address;
    this.remotePort = remotePort;
    starts++;
    running = true;
    return port;
  }

  @override
  Future<void> stop() async {
    stops++;
    running = false;
  }

  @override
  Future<bool> reconnect() async {
    reconnects++;
    if (address.isEmpty || remotePort <= 0) {
      return false;
    }
    await stop();
    await start(address, remotePort);
    return true;
  }

  @override
  Future<TailcatPathInfo> getPathInfo() async => TailcatPathInfo(
    running: running,
    path: running ? mockPath : 'offline',
    regionId: mockRegionId,
    regionCode: mockRegionCode,
  );
}
