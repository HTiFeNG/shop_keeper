import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 识别结果面板：把 OCR 认出来的每一行列出来，点一下就能填进「名称」或「品牌」。
///
/// **为什么让用户自己挑，而不是自动猜**：商品包装上的字是一大堆
/// （品牌、品名、净含量、广告语），靠规则猜「哪个是品牌」经常猜错；猜错之后
/// 用户还得删掉重打，反而比手打更麻烦。点一下的成本远低于纠正一个错值。
class OcrResultSheet extends StatelessWidget {
  const OcrResultSheet({super.key, required this.lines});

  final List<String> lines;

  /// 打开面板。返回 `(要填的文本, 是不是品牌)`；用户直接关掉则为 null。
  static Future<(String, bool)?> show(
      BuildContext context, List<String> lines) {
    return showModalBottomSheet<(String, bool)>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppTheme.cardBackground,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => OcrResultSheet(lines: lines),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ConstrainedBox(
        // 最多占 70% 屏高：结果多时能滚，结果少时不留大片空白
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.7,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('认到 ${lines.length} 段文字',
                      style: TextStyle(
                          fontSize: AppTheme.fontCardTitle,
                          fontWeight: FontWeight.w600)),
                  const SizedBox(height: 4),
                  Text('点右边按钮，填进「名称」或「品牌」',
                      style: TextStyle(
                          fontSize: AppTheme.fontCaption,
                          color: AppTheme.textSecondary)),
                ],
              ),
            ),
            const Divider(height: 1),
            Flexible(
              child: ListView.separated(
                shrinkWrap: true,
                padding: const EdgeInsets.symmetric(vertical: 4),
                itemCount: lines.length,
                separatorBuilder: (_, _) =>
                    const Divider(height: 1, indent: 16, endIndent: 16),
                itemBuilder: (context, i) => _row(context, lines[i]),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(BuildContext context, String text) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: AppTheme.fontBody),
            ),
          ),
          const SizedBox(width: 8),
          _pickBtn(context, '名称', text, asBrand: false),
          const SizedBox(width: 6),
          _pickBtn(context, '品牌', text, asBrand: true),
        ],
      ),
    );
  }

  Widget _pickBtn(BuildContext context, String label, String text,
      {required bool asBrand}) {
    return TextButton(
      onPressed: () => Navigator.pop(context, (text, asBrand)),
      style: TextButton.styleFrom(
        minimumSize: const Size(0, 36),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        // 品牌用橙底（和商品行里的品牌标签呼应），名称用中性底
        backgroundColor:
            asBrand ? AppTheme.orangeSurface : AppTheme.background,
        foregroundColor:
            asBrand ? AppTheme.primaryText : AppTheme.textSecondary,
      ),
      child: Text(label, style: TextStyle(fontSize: AppTheme.fontSmall)),
    );
  }
}
