import 'dart:async';

class IncomingTransfer {
  IncomingTransfer(
      {required this.address,
      required this.sender,
      required this.size,
      this.fileName});

  final String address;
  final String sender;
  final int size;
  final String? fileName;
  final _answer = Completer<bool>();

  bool get isFile => fileName != null;
  bool get answered => _answer.isCompleted;
  Future<bool> get answer => _answer.future;
  void respond(bool accept) {
    if (!answered) _answer.complete(accept);
  }

  static bool risky(String name) => RegExp(
        r'\.(exe|msi|bat|cmd|com|scr|ps1|vbs|js|jar|lnk|url|reg|hta|apk|aab|dmg|pkg|app|command|sh|desktop|iso|mobileconfig|workflow|scpt)[. ]*$',
        caseSensitive: false,
      ).hasMatch(name);
}
