/// OCR 结果的文本规整（纯 Dart，无平台依赖 —— 方便单测）。
///
/// 为什么要抽出来：ML Kit 本身没法在单测里跑（它是原生能力），
/// 但「认出来的字怎么清洗、哪些行该丢」是纯逻辑，也是最容易埋错的地方。
/// 放在这里就能直接测，不用等真机。
library;

/// 规整一行：全角转半角、压缩空白、去掉首尾装饰符号。
///
/// 包装上的文字常带「·」「|」「—」之类的装饰，直接塞进输入框很难看，
/// 统一清掉两端的就行（中间的保留，比如「净含量·550ml」）。
String normalizeOcrLine(String raw) {
  final buf = StringBuffer();
  for (final rune in raw.runes) {
    var ch = String.fromCharCode(rune);
    final code = ch.codeUnitAt(0);
    // 全角 ASCII（！～）转半角，否则「５５０ｍｌ」这种既搜不到也读不顺
    if (code >= 0xFF01 && code <= 0xFF5E) {
      ch = String.fromCharCode(code - 0xFEE0);
    }
    buf.write(ch);
  }
  return buf
      .toString()
      .replaceAll(RegExp(r'[\u3000\s]+'), ' ')
      .replaceAll(RegExp(r'^[\s·•・*#_—\-|:：]+'), '')
      .replaceAll(RegExp(r'[\s·•・*#_—\-|:：]+$'), '')
      .trim();
}

/// 这一行值不值得作为候选。
///
/// - 太短（单字符）：多半是图标、边框、噪点误识别
/// - 太长（>40）：多半是几行文字被排版粘连成了一整段
/// - 全是符号：同样不是有效文字
bool isUsefulOcrLine(String text) {
  if (text.length < 2 || text.length > 40) return false;
  // 至少要有一个「有信息量」的字符：汉字、字母或数字。
  // 只由符号组成的行（"———"、"· ·"）基本都是框线之类。
  return RegExp(r'[\u4e00-\u9fa5A-Za-z0-9]').hasMatch(text);
}
