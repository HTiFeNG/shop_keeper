/// Web / 桌面端占位实现：ML Kit 只在 Android / iOS 上可用。
///
/// 界面已由 `canUseOcr` 挡住入口，正常不会走到这里；万一有漏网的调用，
/// 也只是「没识别到文字」，不会崩。
class OcrService {
  OcrService._();
  static final OcrService instance = OcrService._();

  /// 当前平台是否真的能识别（stub 恒为 false）
  bool get available => false;

  Future<List<String>> recognizeLines(String imagePath) async => const [];

  Future<void> dispose() async {}
}
