import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lan_transfer_clipboard/src/models/lan_peer.dart';
import 'package:lan_transfer_clipboard/src/services/lan_transfer_service.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;

  @override
  Future<String> getApplicationSupportPath() async => '${root.path}/support';
  @override
  Future<String> getApplicationDocumentsPath() async => '${root.path}/docs';
}

class _Receiver extends LanTransferService {
  _Receiver({super.maxPerAddress, super.confirmationTimeout})
      : super(fileTimeout: const Duration(seconds: 2)) {
    onOffer = (transfer) => transfer.respond(true);
  }
  int free = 10 * 1024 * 1024 * 1024;
  @override
  Future<int> availableBytes() async => free;
  bool failBind = false;
  RawDatagramSocket? udp;
  @override
  Future<RawDatagramSocket> bindDiscoverySocket() async {
    if (failBind) throw const SocketException('UDP unavailable');
    return udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
  }
}

void main() {
  late Directory root;
  late _Receiver service;
  late HttpClient client;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('receiver-test-');
    final original = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root);
    service = _Receiver();
    client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await service.stop();
      PathProviderPlatform.instance = original;
      await root.delete(recursive: true);
    });
  });

  Uri url(String path) => Uri.http('127.0.0.1:${service.localPort}', path);

  Future<HttpClientResponse> offer(String path, int size,
      {_Receiver? target, String name = 'same.bin'}) async {
    final port = (target ?? service).localPort;
    final request =
        await client.postUrl(Uri.http('127.0.0.1:$port', '/offer$path'));
    request.contentLength = 0;
    request.headers.set('X-Transfer-Size', size);
    if (path == '/file') {
      request.headers.set('X-File-Name', Uri.encodeComponent(name));
    }
    final response = await request.close();
    await response.drain<void>();
    return response;
  }

  Future<int> postClipboard(String body, {_Receiver? target}) async {
    final port = (target ?? service).localPort;
    final bytes = utf8.encode(body);
    final approval = await offer('/clipboard', bytes.length, target: target);
    if (approval.statusCode != 204) return approval.statusCode;
    final request =
        await client.postUrl(Uri.http('127.0.0.1:$port', '/clipboard'));
    request.contentLength = bytes.length;
    request.headers
        .set('X-Transfer-Token', approval.headers.value('X-Transfer-Token')!);
    request.add(bytes);
    final response = await request.close();
    await response.drain<void>();
    return response.statusCode;
  }

  Future<int> clipboard(String value, {_Receiver? target}) =>
      postClipboard(jsonEncode({'text': value}), target: target);

  Future<int> upload(List<int> bytes, {String? token}) async {
    final request = await client.postUrl(url('/file'));
    request.contentLength = bytes.length;
    if (token != null) request.headers.set('X-Transfer-Token', token);
    request.add(bytes);
    final response = await request.close();
    await response.drain<void>();
    return response.statusCode;
  }

  Future<int> file(int value) async {
    final approval = await offer('/file', 1);
    if (approval.statusCode != 204) return approval.statusCode;
    return upload([value], token: approval.headers.value('X-Transfer-Token'));
  }

  Future<Socket> beginUpload() async {
    final approval = await offer('/file', 20);
    expect(approval.statusCode, 204);
    final token = approval.headers.value('X-Transfer-Token')!;
    final socket = await Socket.connect('127.0.0.1', service.localPort!);
    addTearDown(socket.destroy);
    socket.write(
        'POST /file HTTP/1.1\r\nHost: localhost\r\nX-Transfer-Token: $token\r\nContent-Length: 20\r\nConnection: close\r\n\r\nx');
    await socket.flush();
    return socket;
  }

  test(
      'history is durable at acknowledgement and concurrent names stay distinct',
      () async {
    await service.start();
    final statuses = await Future.wait([file(1), file(2)]);
    expect(await clipboard('hello'), 204);
    expect(statuses, everyElement(204));
    final history = File('${root.path}/support/received-items.json');
    expect(jsonDecode(await history.readAsString()), hasLength(3));
    await service.stop();
    service = _Receiver();
    await service.start();
    expect(service.receivedItems.map((e) => e.title),
        unorderedEquals(['same.bin', 'same (1).bin', 'Clipboard text']));
    final files = service.receivedItems.where((e) => e.title.endsWith('.bin'));
    expect(files.map((e) => File(e.detail).readAsBytesSync().single),
        unorderedEquals([1, 2]));
    expect(service.receivedItems.any((e) => e.detail == 'hello'), isTrue);
  });

  test('a failed history write is not acknowledged and the next write succeeds',
      () async {
    await service.start();
    final obstruction =
        Directory('${root.path}/support/received-items.json.tmp');
    await obstruction.create();
    expect(await clipboard('failed'), 500);
    expect(service.receivedItems, isEmpty);
    await obstruction.delete();
    expect(await clipboard('ok'), 204);
    expect(service.receivedItems.single.detail, 'ok');
  });

  test('slow upload allows clipboard, times out and removes staging', () async {
    await service.start();
    final socket = await beginUpload();
    final docs = Directory('${root.path}/docs');
    await Stream.periodic(const Duration(milliseconds: 10))
        .firstWhere(
          (_) => docs.existsSync() && docs.listSync().isNotEmpty,
        )
        .timeout(const Duration(seconds: 2));
    expect(await clipboard('during upload'), 204);
    expect(service.receivedItems.single.detail, 'during upload');
    final reply = await socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 5));
    expect(reply, anyOf(isEmpty, startsWith('HTTP/1.1 408')));
    await Stream.periodic(const Duration(milliseconds: 10))
        .firstWhere((_) => docs.listSync().isEmpty)
        .timeout(const Duration(seconds: 2));
    expect(service.receivedItems, hasLength(1));
    expect(await file(3), 204);
  });

  test('a full receiver refuses excess work until a slot is free', () async {
    service = _Receiver(maxPerAddress: 4);
    await service.start();
    final sockets = await Future.wait(List.generate(4, (_) => beginUpload()));
    final docs = Directory('${root.path}/docs');
    await Stream.periodic(const Duration(milliseconds: 10))
        .firstWhere((_) => docs.existsSync() && docs.listSync().length == 4)
        .timeout(const Duration(seconds: 2));
    expect(await clipboard('busy'), 503);
    for (final socket in sockets) {
      socket.destroy();
    }
    await Stream.periodic(const Duration(milliseconds: 10))
        .firstWhere((_) => docs.listSync().isEmpty)
        .timeout(const Duration(seconds: 5));
    expect(await clipboard('retry'), 204);
    expect(service.receivedItems.single.detail, 'retry');
  });

  test('corrupt history rows are isolated and original history is backed up',
      () async {
    final history = File('${root.path}/support/received-items.json');
    await history.create(recursive: true);
    final original = jsonEncode([
      {'type': 'clipboard', 'detail': 'first'},
      {'detail': 42},
      {'type': 'clipboard', 'detail': 'last'},
    ]);
    await history.writeAsString(original);
    await service.start();
    expect(service.receivedItems.map((e) => e.detail), ['first', 'last']);
    expect(await clipboard('new'), 204);
    final saved = jsonDecode(await history.readAsString()) as List;
    expect(saved.map((e) => e['detail']), ['new', 'first', 'last']);
    final backup = history.parent
        .listSync()
        .whereType<File>()
        .singleWhere((f) =>
            f.uri.pathSegments.last.startsWith('received-items.json.corrupt-'));
    expect(await backup.readAsString(), original);
  });

  test('two receivers sharing history preserve every acknowledged item',
      () async {
    await service.start();
    final other = _Receiver();
    addTearDown(other.stop);
    await other.start();
    expect(await clipboard('one'), 204);
    expect(await clipboard('two', target: other), 204);
    expect(
        await Future.wait(
            [clipboard('three'), clipboard('four', target: other)]),
        everyElement(204));
    final history = File('${root.path}/support/received-items.json');
    final saved = jsonDecode(await history.readAsString()) as List;
    expect(saved.map((e) => e['detail']),
        unorderedEquals(['one', 'two', 'three', 'four']));
  });

  test('invalid clipboard requests never create an empty history item',
      () async {
    await service.start();
    for (final body in ['{}', 'null', '{"text":23}', '{"text":" "}', '{']) {
      expect(await postClipboard(body), 400, reason: body);
    }
    expect(service.receivedItems, isEmpty);
    expect(await clipboard('valid'), 204);
  });

  test('oversized clipboard returns 413 without resetting the connection',
      () async {
    await service.start();
    expect(await clipboard('a' * (11 * 1024 * 1024)), 413);
    expect(service.receivedItems, isEmpty);
    expect(await clipboard('valid'), 204);
  });

  test('foreground transitions cannot keep a disconnected peer online',
      () async {
    await service.start();
    final sender =
        await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(sender.close);
    final hello = utf8.encode(
        jsonEncode({'type': 'hello', 'deviceId': 'test-peer', 'port': 12345}));
    sender.send(hello, InternetAddress.loopbackIPv4, service.udp!.port);
    await Stream.periodic(const Duration(milliseconds: 10))
        .firstWhere((_) => service.peers.isNotEmpty)
        .timeout(const Duration(seconds: 2));
    for (var i = 0; i < 4; i++) {
      await Future<void>.delayed(const Duration(seconds: 4));
      await service.resumeDiscovery();
    }
    expect(service.peers, isEmpty);
  });

  LanPeer peer() => LanPeer.fromHello(
      {'deviceId': 'peer', 'port': service.localPort}, '127.0.0.1');

  test('real sender waits for approval, then delivers the agreed file and text',
      () async {
    await service.start();
    final decisions = <String>[];
    service.onOffer = (t) {
      decisions.add(t.fileName ?? 'text');
      t.respond(true);
    };
    await service.sendFile(peer(),
        fileName: '中文.txt', fileLength: 2, bytes: Stream.value([10, 20]));
    await service.sendClipboard(peer(), '你好');
    expect(decisions, ['中文.txt', 'text']);
    expect(service.receivedItems.first.detail, '你好');
    expect(
        await File(service.receivedItems.last.detail).readAsBytes(), [10, 20]);
  });

  test('decline and timeout never start the upload', () async {
    service = _Receiver(confirmationTimeout: const Duration(milliseconds: 100));
    await service.start();
    var read = false;
    Stream<List<int>> data() async* {
      read = true;
      yield [1];
    }

    service.onOffer = (t) => t.respond(false);
    await expectLater(
        service.sendFile(peer(), fileName: 'a', fileLength: 1, bytes: data()),
        throwsA(isA<HttpException>()));
    expect(read, isFalse);
    expect(await clipboard('private'), 403);
    service.onOffer = (_) {};
    expect((await offer('/file', 1)).statusCode, 408);
    service.onOffer = null;
    expect((await offer('/file', 1)).statusCode, 403);
    expect(service.receivedItems, isEmpty);
    expect(Directory('${root.path}/docs').existsSync(), isFalse);
  });

  test('direct writes, mismatched size and approval reuse are rejected',
      () async {
    await service.start();
    expect(await upload([1]), 403);
    final first = await offer('/file', 2);
    final wrong = first.headers.value('X-Transfer-Token');
    expect(await upload([1], token: wrong), 400);
    expect(await upload([1, 2], token: wrong), 403);
    final approved = await offer('/file', 1);
    final token = approved.headers.value('X-Transfer-Token');
    expect(await upload([3], token: token), 204);
    expect(await upload([4], token: token), 403);
    expect(service.receivedItems, hasLength(1));
  });

  test(
      'limits and space reservations apply before prompting and before writing',
      () async {
    await service.start();
    int prompts = 0;
    service.onOffer = (t) {
      prompts++;
      t.respond(true);
    };
    expect(
        (await offer('/file', LanTransferService.maxFileBytes + 1)).statusCode,
        413);
    expect((await offer('/clipboard', 1024 * 1024 + 1)).statusCode, 413);
    service.free = LanTransferService.reserveBytes + 3;
    expect((await offer('/file', 4)).statusCode, 507);
    expect(prompts, 0);
    final first = await offer('/file', 2);
    expect(first.statusCode, 204);
    expect((await offer('/file', 2)).statusCode, 507);
    expect((await offer('/file', 1)).statusCode, 204);
    expect((await offer('/clipboard', 20)).statusCode, 503);
    service.free = 0;
    expect(await upload([1, 2], token: first.headers.value('X-Transfer-Token')),
        507);
    expect(service.receivedItems, isEmpty);
  });

  test('failed startup releases HTTP and closed discovery recovers', () async {
    service.failBind = true;
    await service.start();
    expect(service.localPort, isNull);
    expect(service.discoveryError, isNotNull);
    service.failBind = false;
    await service.resumeDiscovery();
    expect(service.discoveryError, isNull);
    final previous = service.udp!;
    previous.close();
    await Stream.periodic(const Duration(milliseconds: 20))
        .firstWhere(
          (_) => service.udp != previous && service.discoveryError == null,
        )
        .timeout(const Duration(seconds: 6));
    expect(await clipboard('recovered'), 204);
  });
}
