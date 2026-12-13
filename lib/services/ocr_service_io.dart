import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';

import '../utils/ocr_text.dart';

/// 图片文字识别（离线，ML Kit 中文模型）。
///
/// 用途：录商品时不用一个字一个字打 —— 拍一下包装 / 价签 / 手写标签，
/// 把识别到的文字列出来，点一下就能填进「名称」或「品牌」。
///
/// 三个关键约束：
/// - **只在 Android / iOS 可用**（ML Kit 是原生能力）。调用方先用 `canUseOcr` 判断。
/// - **中文模型不是默认带的**：`google_mlkit_text_recognition` 只内置 Latin，
///   中文必须在 `android/app/build.gradle.kts` 里显式加
///   `com.google.mlkit:text-recognition-chinese`，否则中文会认成乱码。
/// - **离线**：照片不出手机，店里断网也能用，也不花任何调用费用。
class OcrService {
  OcrService._();
  static final OcrService instance = OcrService._();

  TextRecognizer? _recognizer;

  /// 识别器建一次就复用：每次 new 一个都要重新加载模型，慢且费内存。
  TextRecognizer get _engine =>
      _recognizer ??= TextRecognizer(script: TextRecognitionScript.chinese);

  bool get available => true;

  /// 识别一张图，返回**按行**的文本（已去空行、去重、过滤噪声）。
  ///
  /// 不直接返回 `recognizedText.text`：调用方要的是「一行行可点选的候选」，
  /// 而不是一大坨连在一起的文字。
  Future<List<String>> recognizeLines(String imagePath) async {
    final input = InputImage.fromFilePath(imagePath);
    final result = await _engine.processImage(input);

    final seen = <String>{};
    final lines = <String>[];
    for (final block in result.blocks) {
      for (final line in block.lines) {
        final text = normalizeOcrLine(line.text);
        // 噪声行（单字符 / 超长粘连 / 纯符号）在这里丢掉
        if (!isUsefulOcrLine(text)) continue;
        if (seen.add(text)) lines.add(text);
      }
    }
    return lines;
  }

  /// 释放原生资源。App 由系统回收，正常流程不必显式调用；
  /// 留在这里是为了将来做「识别完立刻释放」的省内存方案。
  Future<void> dispose() async {
    await _recognizer?.close();
    _recognizer = null;
  }
}
