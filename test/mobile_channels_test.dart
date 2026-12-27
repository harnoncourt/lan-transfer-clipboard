import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lan_transfer_clipboard/src/services/mobile_channels.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('mobile calls match the Android and iOS channel contracts', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const files = MethodChannel('app.local.lan_transfer_clipboard/files');
    const platform = MethodChannel('app.local.lan_transfer_clipboard/platform');
    addTearDown(() {
      messenger.setMockMethodCallHandler(files, null);
      messenger.setMockMethodCallHandler(platform, null);
    });
    messenger.setMockMethodCallHandler(files, (call) async {
      expect(call.method, 'saveToDownloads');
      expect(call.arguments, {
        'sourcePath': '/tmp/a.txt',
        'fileName': 'a.txt',
        'relativePath': 'Download/LAN Transfer',
      });
      return {'path': '/downloads/a.txt'};
    });
    messenger.setMockMethodCallHandler(platform, (call) async {
      return switch (call.method) {
        'availableBytes' when call.arguments == '/downloads' => 5000000000,
        'getWifiIpv4Address' => '10.0.12.8',
        'getBroadcastAddresses' => ['10.0.13.255'],
        _ => throw MissingPluginException(call.method),
      };
    });

    expect(await saveToDownloads('/tmp/a.txt', 'a.txt'),
        {'path': '/downloads/a.txt'});
    expect(await availableBytes('/downloads'), 5000000000);
    expect(await getWifiIpv4Address(), '10.0.12.8');
    expect(await getBroadcastAddresses(), ['10.0.13.255']);
  });
}
