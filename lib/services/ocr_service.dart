/// OCR 门面：按平台选择真实实现。
///
/// ML Kit 没有 Web 实现，直接 `import 'package:google_mlkit_text_recognition/...'`
/// 会让 `flutter build web` 直接失败 —— 所以用 conditional export 把 IO 实现
/// 隔离出去。Web 端拿到的是 stub；界面本来就由 `canUseOcr` 挡住了入口。
///
/// （同 `export_web.dart` 那套思路：平台专属能力只在自己的文件里 import。）
library;

export 'ocr_service_stub.dart' if (dart.library.io) 'ocr_service_io.dart';
