import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../models/incoming_transfer.dart';
import '../models/lan_peer.dart';
import '../models/received_item.dart';
import 'device_identity.dart';
import 'mobile_channels.dart' as mobile;

class LanTransferService extends ChangeNotifier {
  LanTransferService({
    Duration connectionTimeout = const Duration(seconds: 10),
    Duration clipboardTimeout = const Duration(seconds: 15),
    Duration fileTimeout = const Duration(seconds: 60),
    this.confirmationTimeout = const Duration(seconds: 60),
    this.maxPerAddress = 2,
  })  : _connectionTimeout = connectionTimeout,
        _clipboardTimeout = clipboardTimeout,
        _fileTimeout = fileTimeout;

  static const int discoveryPort = 45671;
  static const int _maxStoredReceivedItems = 300;
  static const int _maxClipboardBytes = 1024 * 1024;
  static const int maxFileBytes = 2 * 1024 * 1024 * 1024;
  static const int reserveBytes = 512 * 1024 * 1024;
  static const _tokenHeader = 'X-Transfer-Token';
  final Duration confirmationTimeout;
  final int maxPerAddress;
  void Function(IncomingTransfer)? onOffer;
  final _transfers = <IncomingTransfer>{};
  final _approved =
      <String, ({IncomingTransfer transfer, DateTime deadline, Timer timer})>{};

  final Duration _connectionTimeout;
  final Duration _clipboardTimeout;
  final Duration _fileTimeout;

  final Map<String, LanPeer> _peers = {};
  final List<ReceivedItem> _receivedItems = [];
  List<String> _localAddresses = const [];
  List<String> _iosBroadcastAddresses = const [];

  RawDatagramSocket? _discoverySocket;
  StreamSubscription<RawSocketEvent>? _discoverySubscription;
  HttpServer? _httpServer;
  Timer? _heartbeatTimer;
  Timer? _pruneTimer;
  DeviceIdentity? _identity;
  bool _started = false;
  bool _wanted = false;
  bool _paused = false;
  Future<void>? _connecting;
  Timer? _retry;
  String? _discoveryError;
  String? get discoveryError => _discoveryError;
  // POSIX locks are per process, so instances in this isolate also share a queue.
  static Future<void> _historyWrite = Future.value();
  final Set<Future<void>> _requests = {};

  List<LanPeer> get peers {
    final values = _peers.values.toList()
      ..sort((a, b) => a.deviceName.compareTo(b.deviceName));
    return values;
  }

  List<ReceivedItem> get receivedItems => List.unmodifiable(_receivedItems);

  int? get localPort => _httpServer?.port;

  String get localDeviceName => _identity?.deviceName ?? 'LAN device';

  String get localPlatform => _identity?.platform ?? Platform.operatingSystem;

  List<String> get localAddresses => List.unmodifiable(_localAddresses);

  Future<Directory> getReceivedDirectory() async {
    if (Platform.isAndroid) {
      return Directory('/storage/emulated/0/Download/LAN Transfer');
    }

    return getApplicationDocumentsDirectory();
  }

  Future<void> start() {
    _wanted = true;
    return _started ? Future.value() : _connect();
  }

  Future<void> _connect() =>
      _connecting ??= _open().whenComplete(() => _connecting = null);

  Future<void> _open() async {
    _retry?.cancel();
    try {
      if (!_started) {
        _identity = await DeviceIdentity.load();
        final history = await _readHistory(await _receivedItemsFile());
        _receivedItems
          ..clear()
          ..addAll(history);
      }
      _localAddresses = await _loadLocalAddresses();
      _iosBroadcastAddresses = await _loadIosBroadcastAddresses();
      if (!_started) {
        _httpServer = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      }
      await _bindDiscoverySocket();
      if (!_started) _serveHttp(_httpServer!);
      _started = true;
      _discoveryError = null;
      _startTimers();
      _sendHelloBurst();
      notifyListeners();
    } catch (error) {
      if (!_started) {
        await _httpServer?.close(force: true);
        _httpServer = null;
      }
      _discoveryFailed(error);
    }
  }

  void _discoveryFailed(Object error) {
    _discoverySocket?.close();
    _discoverySocket = null;
    _discoveryError = error.toString();
    if (_wanted && !_paused) {
      _retry?.cancel();
      _retry = Timer(const Duration(seconds: 3), _connect);
    }
    notifyListeners();
  }

  Future<void> stop() async {
    _wanted = false;
    for (final transfer in _transfers) {
      transfer.respond(false);
    }
    for (final approval in _approved.values) {
      approval.timer.cancel();
    }
    _approved.clear();
    _transfers.clear();
    _retry?.cancel();
    await _connecting;
    _started = false;
    _heartbeatTimer?.cancel();
    _pruneTimer?.cancel();
    await _discoverySubscription?.cancel();
    _discoverySubscription = null;
    _discoverySocket?.close();
    _discoverySocket = null;
    await _httpServer?.close(force: true);
    _httpServer = null;
    await Future.wait(_requests.toList());
  }

  void pauseDiscoveryPruning() {
    _paused = true;
    _retry?.cancel();
    _pruneTimer?.cancel();
  }

  Future<void> resumeDiscovery() {
    _paused = false;
    if (!_wanted) return Future.value();
    _prunePeers();
    return _connect();
  }

  Future<void> sendClipboard(LanPeer peer, String text) async {
    if (text.trim().isEmpty) throw const HttpException('剪贴板为空');
    final body = utf8.encode(jsonEncode({'text': text}));
    if (body.length > _maxClipboardBytes) {
      throw const HttpException('剪贴板内容超过 1 MiB');
    }
    await _send(peer, body.length, Stream.value(body), _clipboardTimeout);
  }

  Future<void> sendFile(
    LanPeer peer, {
    required String fileName,
    required int fileLength,
    required Stream<List<int>> bytes,
  }) async {
    if (fileLength < 0 || fileLength > maxFileBytes) {
      throw const HttpException('文件大小无效或超过 2 GiB');
    }
    await _send(peer, fileLength, bytes, _uploadTimeout(fileLength),
        fileName: _safeFileName(fileName));
  }

  Future<void> _send(
      LanPeer peer, int size, Stream<List<int>> bytes, Duration timeout,
      {String? fileName}) async {
    final client = HttpClient()..connectionTimeout = _connectionTimeout;
    final path = fileName == null ? '/clipboard' : '/file';
    try {
      final offer = await client
          .postUrl(peer.baseUri.resolve('/offer$path'))
          .timeout(_connectionTimeout);
      offer.followRedirects = false;
      offer.contentLength = 0;
      offer.headers.set('X-Transfer-Size', size);
      offer.headers.set('X-Device-Name', Uri.encodeComponent(localDeviceName));
      if (fileName != null) {
        offer.headers.set('X-File-Name', Uri.encodeComponent(fileName));
      }
      final decision =
          await offer.close().timeout(confirmationTimeout + _connectionTimeout);
      _checkResponse(decision);
      final token = decision.headers.value(_tokenHeader);
      if (token == null || token.isEmpty) {
        throw const HttpException('对方未确认接收，请升级应用');
      }
      await decision.drain<void>().timeout(_connectionTimeout);
      final request = await client
          .postUrl(peer.baseUri.resolve(path))
          .timeout(_connectionTimeout);
      request.followRedirects = false;
      request.headers.set(_tokenHeader, token);
      request.headers.contentType =
          fileName == null ? ContentType.json : ContentType.binary;
      request.contentLength = size;
      await request.addStream(bytes).timeout(timeout);
      _checkResponse(await request.close().timeout(timeout));
    } finally {
      client.close(force: true);
    }
  }

  void _checkResponse(HttpClientResponse response) {
    if (response.statusCode == HttpStatus.noContent) return;
    throw HttpException(switch (response.statusCode) {
      403 => '对方拒绝接收或授权已失效',
      404 => '对方不支持接收确认，请升级应用',
      408 => '等待对方确认或传输超时',
      413 => '内容超过接收上限',
      503 => '对方接收任务已满，请稍后重试',
      507 => '对方存储空间不足或无法读取',
      _ => '传输失败：${response.statusCode}',
    });
  }

  Duration _uploadTimeout(int fileLength) {
    // Allow at least 1 MB/s before declaring an upload stalled, so large
    // files over slow links are not cut off by the base timeout.
    final transferSeconds = (fileLength / (1024 * 1024)).ceil();
    return _fileTimeout + Duration(seconds: transferSeconds);
  }

  void _serveHttp(HttpServer server) {
    server.listen((request) {
      if (_requests.length >= 4) {
        unawaited(_reject(request, HttpStatus.serviceUnavailable));
        return;
      }
      final task = _receive(request);
      _requests.add(task);
      unawaited(task.whenComplete(() => _requests.remove(task)));
    });
  }

  Future<void> _receive(HttpRequest request) async {
    try {
      await _handleHttpRequest(request);
    } on TimeoutException {
      await _reject(request, HttpStatus.requestTimeout);
    } on FormatException {
      await _reject(request, HttpStatus.badRequest);
    } catch (_) {
      await _reject(request, HttpStatus.internalServerError);
    }
  }

  Future<void> _reject(HttpRequest request, int status) async {
    try {
      request.response.persistentConnection = false;
      request.response.statusCode = status;
      await request.response.close();
    } catch (_) {
      // The sender may already have disconnected.
    }
  }

  Stream<List<int>> _body(HttpRequest request, Duration idle) =>
      request.timeout(idle, onTimeout: (sink) {
        sink.addError(TimeoutException('Receive timed out', idle));
        sink.close();
      });

  Future<void> _handleHttpRequest(HttpRequest request) async {
    if (request.method == 'GET' && request.uri.path == '/info') {
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(_helloPayload()));
      await request.response.close();
      return;
    }

    final path = request.uri.path;
    if (request.method == 'POST') {
      final address = request.connectionInfo!.remoteAddress.address;
      if (path == '/offer/file' || path == '/offer/clipboard') {
        return _offer(request, address, path == '/offer/file');
      }
      if (path == '/file' || path == '/clipboard') {
        final token = request.headers.value(_tokenHeader);
        final approval = _approved[token];
        if (approval == null || approval.transfer.address != address) {
          return _reject(request, HttpStatus.forbidden);
        }
        // Consume before the first await, including on a mismatched upload.
        _approved.remove(token);
        approval.timer.cancel();
        final transfer = approval.transfer;
        try {
          if (!DateTime.now().isBefore(approval.deadline)) {
            return _reject(request, HttpStatus.forbidden);
          }
          if (transfer.isFile != (path == '/file') ||
              request.contentLength != transfer.size ||
              request.headers.value('X-File-Name') != null) {
            return _reject(request, HttpStatus.badRequest);
          }
          if (transfer.isFile && !await _hasSpace()) {
            return _reject(request, 507);
          }
          await _receiveContent(request, transfer);
        } finally {
          _transfers.remove(transfer);
        }
        return;
      }
    }
    return _reject(request, HttpStatus.notFound);
  }

  Future<void> _offer(HttpRequest request, String address, bool isFile) async {
    final headers = request.headers;
    final size = int.tryParse(headers.value('X-Transfer-Size') ?? '');
    final name = Uri.decodeComponent(headers.value('X-File-Name') ?? '');
    final sender = Uri.decodeComponent(headers.value('X-Device-Name') ?? '');
    if (request.contentLength != 0 ||
        size == null ||
        size < 0 ||
        isFile != name.isNotEmpty ||
        (!isFile && size == 0) ||
        utf8.encode(name).length > 255 ||
        sender.length > 128) {
      return _reject(request, HttpStatus.badRequest);
    }
    if (size > (isFile ? maxFileBytes : _maxClipboardBytes)) {
      return _reject(request, HttpStatus.requestEntityTooLarge);
    }
    if (!_wanted || onOffer == null) {
      return _reject(request, HttpStatus.forbidden);
    }
    if (_transfers.length >= 4 ||
        _transfers.where((t) => t.address == address).length >= maxPerAddress) {
      return _reject(request, HttpStatus.serviceUnavailable);
    }
    final transfer = IncomingTransfer(
        address: address,
        sender: sender.replaceAll(_invisible, '').trim(),
        size: size,
        fileName: isFile ? _safeFileName(name) : null);
    _transfers.add(transfer);
    String? token;
    try {
      if (isFile && !await _hasSpace()) return _reject(request, 507);
      if (!_wanted || onOffer == null) {
        return _reject(request, HttpStatus.forbidden);
      }
      final deadline = DateTime.now().add(confirmationTimeout);
      onOffer!(transfer);
      final accepted = await transfer.answer.timeout(confirmationTimeout);
      if (!DateTime.now().isBefore(deadline)) {
        return _reject(request, HttpStatus.requestTimeout);
      }
      if (!accepted || !_wanted) return _reject(request, HttpStatus.forbidden);
      final random = Random.secure();
      final key =
          base64UrlEncode(List.generate(24, (_) => random.nextInt(256)));
      const lifetime = Duration(seconds: 30);
      _approved[key] = (
        transfer: transfer,
        deadline: DateTime.now().add(lifetime),
        timer: Timer(lifetime, () {
          _approved.remove(key);
          _transfers.remove(transfer);
        }),
      );
      token = key;
      request.response.headers.set(_tokenHeader, key);
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
    } finally {
      transfer.respond(false);
      if (token == null) _transfers.remove(transfer);
    }
  }

  @visibleForTesting
  Future<int> availableBytes() async {
    final directory = await getReceivedDirectory();
    if (!Platform.isAndroid) await directory.create(recursive: true);
    return mobile.availableBytes(directory.path);
  }

  Future<bool> _hasSpace() async {
    try {
      final free = await availableBytes().timeout(_connectionTimeout);
      final reserved = _transfers
          .where((t) => t.isFile)
          .fold<int>(0, (sum, t) => sum + t.size);
      return free >= reserveBytes + reserved * (Platform.isAndroid ? 2 : 1);
    } on Exception {
      return false;
    }
  }

  Stream<List<int>> _checkedFile(HttpRequest request, int expected) async* {
    var received = 0;
    await for (final chunk in _body(request, _fileTimeout)) {
      received += chunk.length;
      if (received > expected) throw const FormatException('File too large');
      yield chunk;
    }
    if (received != expected) throw const FormatException('Incomplete file');
  }

  Future<void> _receiveContent(
      HttpRequest request, IncomingTransfer transfer) async {
    if (!transfer.isFile) {
      final String text;
      try {
        final body = await _readBodyWithLimit(
            _body(request, _clipboardTimeout), _maxClipboardBytes);
        if (body == null) {
          return _reject(request, HttpStatus.requestEntityTooLarge);
        }
        final json = jsonDecode(body);
        final value = json is Map ? json['text'] : null;
        if (value is! String || value.trim().isEmpty) {
          return _reject(request, HttpStatus.badRequest);
        }
        text = value;
      } on FormatException {
        return _reject(request, HttpStatus.badRequest);
      }
      await _addReceivedItem(
        ReceivedItem(
          type: ReceivedItemType.clipboard,
          title: 'Clipboard text',
          detail: text,
          receivedAt: DateTime.now(),
        ),
      );
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
      return;
    }

    final savedFile = await _saveReceivedFile(
        transfer.fileName!, _checkedFile(request, transfer.size));
    await _addReceivedItem(ReceivedItem(
      type: ReceivedItemType.file,
      title: savedFile.name,
      detail: savedFile.path,
      receivedAt: DateTime.now(),
    ));
    request.response.statusCode = HttpStatus.noContent;
    await request.response.close();
  }

  Future<String?> _readBodyWithLimit(
    Stream<List<int>> stream,
    int maxBytes,
  ) async {
    final builder = BytesBuilder(copy: false);
    var tooLarge = false;
    await for (final chunk in stream) {
      // Cancelling a partially read HttpRequest can reset the socket before 413.
      if (tooLarge) continue;
      if (builder.length + chunk.length > maxBytes) {
        tooLarge = true;
        builder.clear();
      } else {
        builder.add(chunk);
      }
    }
    return tooLarge ? null : utf8.decode(builder.takeBytes());
  }

  Future<void> _addReceivedItem(ReceivedItem item) {
    final write = _historyWrite.then((_) async {
      final file = await _receivedItemsFile();
      // Lock a stable sibling: renaming the JSON replaces its file identity.
      final lock = await File('${file.path}.lock').open(mode: FileMode.append);
      try {
        await lock.lock(FileLock.blockingExclusive);
        final history = await _readHistory(file, backupInvalid: true);
        final next = [item, ...history.take(_maxStoredReceivedItems - 1)];
        final temp = File('${file.path}.tmp');
        await temp.writeAsString(
            jsonEncode(next.map((e) => e.toJson()).toList()),
            flush: true);
        await temp.rename(file.path);
        _receivedItems
          ..clear()
          ..addAll(next);
      } finally {
        await lock.close();
      }
      notifyListeners();
    });
    _historyWrite = write.catchError((Object _) {});
    return write;
  }

  Future<File> _receivedItemsFile() async {
    final directory = await getApplicationSupportDirectory();
    await directory.create(recursive: true);
    return File('${directory.path}/received-items.json');
  }

  Future<List<ReceivedItem>> _readHistory(File file,
      {bool backupInvalid = false}) async {
    if (!await file.exists()) return [];
    final items = <ReceivedItem>[];
    var invalid = false;
    try {
      final data = jsonDecode(await file.readAsString());
      if (data is! List) throw const FormatException('Expected history list');
      for (final row in data) {
        if (row is! Map<String, dynamic> ||
            row['detail'] is! String ||
            ['title', 'type', 'receivedAt']
                .any((key) => row[key] != null && row[key] is! String)) {
          invalid = true;
          continue;
        }
        items.add(ReceivedItem.fromJson(row));
        if (items.length == _maxStoredReceivedItems) break;
      }
    } on FormatException {
      invalid = true;
    }
    if (invalid && backupInvalid) {
      await file.copy(
          '${file.path}.corrupt-${DateTime.now().microsecondsSinceEpoch}');
    }
    return items;
  }

  Future<_SavedFile> _saveReceivedFile(
    String safeName,
    Stream<List<int>> bytes,
  ) async {
    if (Platform.isAndroid) {
      return _saveAndroidDownload(safeName, bytes);
    }

    final directory = await getApplicationDocumentsDirectory();
    await directory.create(recursive: true);
    final staging = await directory.createTemp('.lan-transfer-');
    try {
      final temp = File('${staging.path}/upload');
      await _writeStreamToFile(temp, bytes);
      final destination = await _reserveFile(directory, safeName);
      try {
        await temp.rename(destination.path);
      } catch (_) {
        await destination.delete();
        rethrow;
      }
      return _SavedFile(
          path: destination.path,
          name: _fileNameFromPath(destination.path, safeName));
    } finally {
      await staging.delete(recursive: true);
    }
  }

  Future<void> _writeStreamToFile(File file, Stream<List<int>> bytes) async {
    final sink = file.openWrite();
    try {
      await sink.addStream(bytes);
      await sink.close();
    } catch (_) {
      // Do not leave a partially written file behind when the transfer fails.
      try {
        await sink.close();
      } catch (_) {}
      try {
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
      rethrow;
    }
  }

  Future<File> _reserveFile(Directory folder, String fileName) async {
    final dotIndex = fileName.lastIndexOf('.');
    final base = dotIndex > 0 ? fileName.substring(0, dotIndex) : fileName;
    final ext = dotIndex > 0 ? fileName.substring(dotIndex) : '';
    var candidate = fileName;
    var index = 1;
    while (true) {
      final file = File('${folder.path}/$candidate');
      try {
        return await file.create(exclusive: true);
      } on PathExistsException {
        // Keep existing files, including names reserved by another upload.
      }
      candidate = '$base ($index)$ext';
      index += 1;
    }
  }

  Future<_SavedFile> _saveAndroidDownload(
    String safeName,
    Stream<List<int>> bytes,
  ) async {
    final tempDirectory = await getTemporaryDirectory();
    await tempDirectory.create(recursive: true);
    final staging = await tempDirectory.createTemp('lan-transfer-');
    final tempFile = File('${staging.path}/upload');
    try {
      await _writeStreamToFile(tempFile, bytes);
      final result = await mobile.saveToDownloads(tempFile.path, safeName);
      final publicPath = result?['path'];
      if (publicPath == null || publicPath.isEmpty) {
        throw const FileSystemException('Android download path is unavailable');
      }
      return _SavedFile(
        path: publicPath,
        name: result?['name'] ?? _fileNameFromPath(publicPath, safeName),
      );
    } finally {
      await staging.delete(recursive: true);
    }
  }

  void _handleDiscoveryEvent(RawSocketEvent event) {
    if (event != RawSocketEvent.read) {
      return;
    }

    Datagram? datagram;
    while ((datagram = _discoverySocket?.receive()) != null) {
      try {
        final packet = datagram!;
        final json =
            jsonDecode(utf8.decode(packet.data)) as Map<String, Object?>;
        if (json['type'] != 'hello' ||
            json['deviceId'] == _identity?.deviceId) {
          continue;
        }
        final peer = LanPeer.fromHello(json, packet.address.address);
        if (!_isValidPort(peer.port)) {
          continue;
        }
        _peers[peer.deviceId] = peer;
        notifyListeners();
      } catch (_) {
        // Ignore packets that do not belong to this app.
      }
    }
  }

  Future<void> _bindDiscoverySocket() async {
    await _discoverySubscription?.cancel();
    _discoverySubscription = null;
    final previousSocket = _discoverySocket;
    _discoverySocket = null;
    previousSocket?.close();

    final socket = await bindDiscoverySocket();
    _discoverySocket = socket;
    try {
      socket.broadcastEnabled = true;
      void failed(Object error) {
        if (identical(socket, _discoverySocket)) _discoveryFailed(error);
      }

      _discoverySubscription = socket.listen((event) {
        try {
          _handleDiscoveryEvent(event);
        } on SocketException catch (error) {
          failed(error);
        }
      }, onError: failed, onDone: () => failed('UDP socket closed'));
    } catch (_) {
      socket.close();
      _discoverySocket = null;
      rethrow;
    }
  }

  @visibleForTesting
  Future<RawDatagramSocket> bindDiscoverySocket() =>
      RawDatagramSocket.bind(InternetAddress.anyIPv4, discoveryPort,
          reuseAddress: true, reusePort: true);

  void _startTimers() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      _sendHello();
    });
    if (_paused || (_pruneTimer?.isActive ?? false)) return;
    _pruneTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _prunePeers();
    });
  }

  void _sendHelloBurst() {
    _sendHello();
    Timer(const Duration(milliseconds: 700), _sendHello);
    Timer(const Duration(milliseconds: 1600), _sendHello);
  }

  void _sendHello() {
    if (!_started) {
      return;
    }

    final socket = _discoverySocket;
    if (socket == null) {
      return;
    }

    final bytes = utf8.encode(jsonEncode(_helloPayload()));
    for (final target in _discoveryTargets()) {
      try {
        socket.send(bytes, InternetAddress(target), discoveryPort);
      } catch (_) {
        // Some platforms reject specific broadcast addresses or have no route
        // until local-network access is granted. Try the remaining targets.
      }
    }
  }

  Map<String, Object?> _helloPayload() {
    return {
      'type': 'hello',
      'deviceId': _identity?.deviceId ?? 'unknown',
      'deviceName': localDeviceName,
      'platform': localPlatform,
      'port': _httpServer!.port,
      'version': 2,
    };
  }

  void _prunePeers() {
    final now = DateTime.now();
    _peers.removeWhere((_, peer) =>
        now.difference(peer.lastSeen) > const Duration(seconds: 15));
    notifyListeners();
  }

  static final _invisible = RegExp(
      r'[\x00-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u202e\u2066-\u2069\ufeff]');

  String _safeFileName(String value) {
    final cleaned = value
        .replaceAll(_invisible, '')
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')
        .trim();
    if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
      return 'received-file';
    }
    return cleaned;
  }

  Future<List<String>> _loadLocalAddresses() async {
    final addresses = <String>{};
    final androidWifiAddress = await _loadAndroidWifiAddress();
    if (androidWifiAddress != null) {
      addresses.add(androidWifiAddress);
    }

    final interfaces = await NetworkInterface.list(
      includeLinkLocal: false,
      type: InternetAddressType.IPv4,
    );

    addresses.addAll(interfaces
        .expand((interface) => interface.addresses)
        .where(_isUsableLanAddress)
        .map((address) => address.address)
        .where(_isUsableLanAddressText));

    return addresses.toList()..sort(_compareLanAddresses);
  }

  Future<String?> _loadAndroidWifiAddress() async {
    if (!Platform.isAndroid) {
      return null;
    }

    try {
      final address = await mobile.getWifiIpv4Address();
      if (address != null && _isUsableLanAddressText(address)) {
        return address;
      }
    } on PlatformException {
      // Fall back to NetworkInterface below.
    } on MissingPluginException {
      // Fall back to NetworkInterface below.
    }
    return null;
  }

  Future<List<String>> _loadIosBroadcastAddresses() async {
    if (!Platform.isIOS) {
      return const [];
    }

    try {
      final addresses = await mobile.getBroadcastAddresses();
      return (addresses ?? const <String>[])
          .where(_isUsableLanAddressText)
          .toSet()
          .toList()
        ..sort();
    } on PlatformException {
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }

  bool _isUsableLanAddress(InternetAddress address) {
    return !address.isLoopback && _isUsableLanAddressText(address.address);
  }

  bool _isValidPort(int port) {
    return port > 0 && port <= 65535;
  }

  bool _isUsableLanAddressText(String address) {
    if (address == '0.0.0.0' ||
        address == '127.0.0.1' ||
        address.startsWith('169.254.')) {
      return false;
    }

    final parts = address.split('.');
    if (parts.length != 4) {
      return false;
    }
    final octets = parts.map(int.tryParse).toList();
    return !octets.any((octet) => octet == null || octet < 0 || octet > 255);
  }

  int _compareLanAddresses(String a, String b) {
    final priority = _addressPriority(a).compareTo(_addressPriority(b));
    if (priority != 0) {
      return priority;
    }
    return a.compareTo(b);
  }

  int _addressPriority(String address) {
    if (address.startsWith('192.168.')) {
      return 0;
    }
    if (address.startsWith('10.')) {
      return 1;
    }
    final parts = address.split('.');
    final second = parts.length > 1 ? int.tryParse(parts[1]) : null;
    if (address.startsWith('172.') &&
        second != null &&
        second >= 16 &&
        second <= 31) {
      return 2;
    }
    return 3;
  }

  Set<String> _discoveryTargets() {
    if (Platform.isIOS && _iosBroadcastAddresses.isNotEmpty) {
      return _iosBroadcastAddresses.toSet();
    }

    final targets = <String>{};
    if (!Platform.isIOS) {
      targets.add('255.255.255.255');
    }

    for (final address in _localAddresses) {
      final parts = address.split('.');
      if (parts.length != 4) {
        continue;
      }

      final octets = parts.map(int.tryParse).toList();
      if (octets.any((octet) => octet == null)) {
        continue;
      }

      // Most home and office LANs use /24 subnets. Directed broadcast reaches
      // Windows and Android networks that ignore the limited broadcast address.
      targets.add('${octets[0]}.${octets[1]}.${octets[2]}.255');
    }

    return targets;
  }

  String _fileNameFromPath(String path, String fallback) {
    final normalized = path.replaceAll('\\', '/');
    final index = normalized.lastIndexOf('/');
    if (index < 0 || index == normalized.length - 1) {
      return fallback;
    }
    return normalized.substring(index + 1);
  }
}

class _SavedFile {
  const _SavedFile({
    required this.path,
    required this.name,
  });

  final String path;
  final String name;
}
