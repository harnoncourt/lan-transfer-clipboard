import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lan_transfer_clipboard/main.dart';
import 'package:lan_transfer_clipboard/src/models/incoming_transfer.dart';
import 'package:lan_transfer_clipboard/src/models/lan_peer.dart';
import 'package:lan_transfer_clipboard/src/services/lan_transfer_service.dart';

class _Sender extends LanTransferService {
  final pending = <String, Completer<void>>{};

  @override
  List<LanPeer> get peers => [
        for (final id in ['Alpha', 'Beta'])
          LanPeer.fromHello(
              {'deviceId': id, 'deviceName': id, 'port': 12345}, '127.0.0.1'),
      ];

  @override
  Future<void> sendClipboard(LanPeer peer, String text) {
    final task = Completer<void>();
    pending[peer.deviceId] = task;
    return task.future;
  }
}

void main() {
  testWidgets(
      'receive prompt warns about executable names and closes on expiry',
      (tester) async {
    final service = _Sender();
    await tester.pumpWidget(LanTransferApp(service: service));
    final file = IncomingTransfer(
        address: '10.0.0.5',
        sender: 'Laptop',
        size: 100,
        fileName: 'setup.EXE');
    service.onOffer!(file);
    await tester.pumpAndSettle();
    expect(find.textContaining('身份未验证'), findsOneWidget);
    expect(find.textContaining('可能运行程序'), findsOneWidget);
    await tester.tap(find.text('拒绝'));
    await tester.pumpAndSettle();
    expect(await file.answer, isFalse);
    final text =
        IncomingTransfer(address: '10.0.0.5', sender: 'Laptop', size: 42);
    service.onOffer!(text);
    await tester.pumpAndSettle();
    expect(find.text('接收剪贴板文本？'), findsOneWidget);
    text.respond(false);
    await tester.pumpAndSettle();
    expect(find.text('接收剪贴板文本？'), findsNothing);
    final next =
        IncomingTransfer(address: '10.0.0.5', sender: 'Laptop', size: 42);
    service.onOffer!(next);
    await tester.pumpAndSettle();
    await tester.tap(find.text('接收'));
    await tester.pumpAndSettle();
    expect(await next.answer, isTrue);
  });

  testWidgets('finishing an earlier send does not replace a later task status',
      (tester) async {
    final service = _Sender();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async =>
            call.method == 'Clipboard.getData' ? {'text': 'sample'} : null);
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(LanTransferApp(service: service));
    for (final device in ['Alpha', 'Beta']) {
      await tester.tap(find.text(device).first);
      await tester.pump();
      await tester.tap(find.text('剪贴板').first);
      await tester.pump();
    }
    service.pending['Alpha']!.complete();
    await tester.pump();
    await tester.pump();
    expect(find.text('正在发送...'), findsOneWidget);
    expect(find.text('剪贴板已发送到 Alpha'), findsNothing);
    service.pending['Beta']!.complete();
    await tester.pumpAndSettle();
    expect(find.text('剪贴板已发送到 Beta'), findsOneWidget);
  });
}
