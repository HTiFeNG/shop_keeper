# ── google_mlkit_text_recognition：未安装的三种文字系统 ────────────────────
#
# 这个插件的 Dart 层对 5 种脚本一视同仁，会引用**全部** Options 类：
#   Latin（包默认内置）、Chinese（我们装了）、Devanagari / Japanese / Korean
#
# 只装中文时，后三者在 APK 里并不存在，R8 在 minifyReleaseWithR8 阶段判定
# 「缺失类」直接让构建失败：
#   ERROR: Missing class com.google.mlkit.vision.text.devanagari.
#          DevanagariTextRecognizerOptions
#
# 这些引用只出现在「请求对应脚本」的分支里 —— 我们固定用
# `TextRecognizer(script: TextRecognitionScript.chinese)`，永远走不到，
# 所以放行是安全的。反过来把 4 个语言库全装进来会多几十 MB，不值得。
-dontwarn com.google.mlkit.vision.text.devanagari.**
-dontwarn com.google.mlkit.vision.text.japanese.**
-dontwarn com.google.mlkit.vision.text.korean.**

# 中文识别器是**确实要用**的：Dart 侧经 MethodChannel 触发，保守起见整包保留，
# 避免 R8 把只被通道间接用到的实现类裁掉（那种崩溃只在真机点「识别」时才出现）。
-keep class com.google.mlkit.vision.text.chinese.** { *; }
