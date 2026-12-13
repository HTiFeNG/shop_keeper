import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 识别结果面板：把 OCR 认出来的每一行列出来，点哪一行就填哪一行。
///
/// 目标字段是**调用时就定好的**（在名称框旁边点 = 填名称），所以面板里
/// 不再让用户选「填名称还是品牌」—— 少一次决策，也少一次点错的机会。
class OcrResultSheet extends StatelessWidget {
  const OcrResultSheet({
    super.key,
    required this.lines,
    required this.targetLabel,
  });

  final List<String> lines;

  /// 要填到哪个字段（"名称" / "品牌"），只用于提示文案
  final String targetLabel;

  /// 打开面板，返回用户点中的那一行；直接关掉则为 null。
  static Future<String?> show(
    BuildContext context,
    List<String> lines, {
    required String targetLabel,
  }) {
    return showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppTheme.cardBackground,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => OcrResultSheet(lines: lines, targetLabel: targetLabel),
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
                  Text('点一行，填进「$targetLabel」',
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

  /// 整行可点 —— 一行就是一次选择，不用再去找右侧的小按钮。
  Widget _row(BuildContext context, String text) {
    return InkWell(
      onTap: () => Navigator.pop(context, text),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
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
            Icon(Icons.add_circle_outline,
                size: 18, color: AppTheme.textSecondary),
          ],
        ),
      ),
    );
  }
}
