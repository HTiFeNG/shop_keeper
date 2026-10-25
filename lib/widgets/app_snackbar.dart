import 'dart:async';

import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 全 App 唯一的轻提示（同一时刻只显示一条）。
///
/// **为什么不用 `SnackBar`**：它贴着**底部**浮起，而本 App 最常用的操作区恰好
/// 也在底部 —— 首页是常用商品快捷条、商品页是批量操作栏。提示一弹出来就盖住
/// 按钮，得等它消失才能点下一个。改成显示在**顶部**、并且用 [IgnorePointer]
/// 放行点击后，提示还在也能继续操作。
///
/// 另外三条约定：
/// - **时长压短**：普通 2 秒、错误 4 秒。提示只是「确认一下」，不该占用户时间。
/// - **不排队**：新提示直接顶掉旧的。`SnackBar` 默认排队，连点几下会积压成一串。
/// - **反色胶囊**：浅色下深底浅字、深色下浅底深字，在任何页面底色上都看得清，
///   不依赖主题的 SnackBar 样式。
///
/// 实现上用 `AnimationController` 而不是 `Timer` 做倒计时：组件的 Ticker 会跟着
/// 测试的 `pumpAndSettle` 一起推进，不会留下「pending timer」让测试报错。
OverlayEntry? _active;

/// 普通提示（保存成功、已导出之类）。
///
/// [actionLabel] / [onAction] 用来做可点动作（比如「撤销」）—— 带动作时这块
/// 提示会**允许点击**（否则按钮点不到），没动作时一律放行点击、不挡操作。
void showToast(
  BuildContext context,
  String msg, {
  int seconds = 2,
  String? actionLabel,
  VoidCallback? onAction,
}) {
  _show(
    context,
    msg,
    seconds: seconds,
    actionLabel: actionLabel,
    onAction: onAction,
  );
}

/// 失败提示：一句人话 + 更久停留 + 可选的「重试」。
///
/// 刻意不把 `$e` 这种裸异常丢给用户 —— 目标用户是中老年店主，
/// 「SocketException: Connection refused」对他们等于没信息。
/// 需要给人看的错误请在这里传成一句中文，技术细节留在日志侧。
void showToastErr(
  BuildContext context,
  String msg, {
  Future<void> Function()? retry,
  int seconds = 4,
}) {
  _show(
    context,
    msg,
    seconds: seconds,
    isError: true,
    actionLabel: retry == null ? null : '重试',
    onAction: retry == null ? null : () => retry(),
  );
}

void _show(
  BuildContext context,
  String msg, {
  required int seconds,
  bool isError = false,
  String? actionLabel,
  VoidCallback? onAction,
}) {
  if (!context.mounted) return;
  final overlay = Overlay.maybeOf(context);
  if (overlay == null) return;

  // 顶掉上一条，绝不排队
  dismissToast();

  // 每条提示只负责移除**自己**：用闭包抓住 entry，而不是回头去动全局的
  // _active —— 否则「连续操作时旧提示的倒计时到点」会把刚弹出来的新提示一起关掉。
  late final OverlayEntry entry;
  entry = OverlayEntry(
    builder: (_) => _ToastLayer(
      msg: msg,
      seconds: seconds,
      isError: isError,
      actionLabel: actionLabel,
      onAction: onAction,
      onExpire: () {
        if (entry.mounted) entry.remove();
        if (identical(_active, entry)) _active = null;
      },
    ),
  );
  _active = entry;
  overlay.insert(entry);
}

/// 立刻收起当前提示（换页面、或要弹别的东西时可以先调一下）。
void dismissToast() {
  final entry = _active;
  _active = null;
  if (entry != null && entry.mounted) entry.remove();
}

class _ToastLayer extends StatefulWidget {
  const _ToastLayer({
    required this.msg,
    required this.seconds,
    required this.isError,
    required this.onExpire,
    this.actionLabel,
    this.onAction,
  });

  final String msg;
  final int seconds;
  final bool isError;

  /// 倒计时结束：移除**这一条**提示（不是全局当前那条）
  final VoidCallback onExpire;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  State<_ToastLayer> createState() => _ToastLayerState();
}

class _ToastLayerState extends State<_ToastLayer>
    with TickerProviderStateMixin {
  late final AnimationController _fade = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 160),
  )..forward();

  /// 存活倒计时。
  ///
  /// **用 `Timer` 而不是 `Ticker`**：`pumpAndSettle` 会把动画一路快进跑完，但
  /// **不会推进 `Timer`** —— 这样测试里「操作后断言提示还在」才成立（`SnackBar`
  /// 也是这个行为）。而我这里又不像 `SnackBar` 那样有框架帮忙清理，所以在
  /// `dispose` 里显式 cancel，避免留下 pending timer 把测试搞红。
  Timer? _lifeTimer;

  @override
  void initState() {
    super.initState();
    _lifeTimer = Timer(Duration(seconds: widget.seconds), widget.onExpire);
  }

  @override
  void dispose() {
    _lifeTimer?.cancel();
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    // 压在 AppBar 下沿，而不是盖住标题
    final top = media.padding.top + kToolbarHeight + 8;

    final fg = widget.isError ? Colors.white : AppTheme.background;
    final hasAction = widget.actionLabel != null && widget.onAction != null;

    final capsule = Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        // 错误用深红（对色弱也够醒目），普通用正文色 —— 两者都是实心块，
        // 与页面底色天然形成对比；深色模式下 `textPrimary` 会变成浅色，
        // 胶囊自动反成「浅底深字」，不用单独维护一套配色。
        color: widget.isError ? const Color(0xFF8E2A24) : AppTheme.textPrimary,
        borderRadius: BorderRadius.circular(12),
        boxShadow: const [
          BoxShadow(
              color: Color(0x33000000), blurRadius: 10, offset: Offset(0, 3)),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            widget.isError ? Icons.error_outline : Icons.check_circle_outline,
            size: 18,
            color: fg,
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              widget.msg,
              style: TextStyle(fontSize: AppTheme.fontCaption, color: fg),
            ),
          ),
          if (hasAction) ...[
            const SizedBox(width: 4),
            TextButton(
              onPressed: () {
                dismissToast();
                widget.onAction!();
              },
              style: TextButton.styleFrom(
                foregroundColor: fg,
                minimumSize: const Size(0, 36),
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              child: Text(widget.actionLabel!),
            ),
          ],
        ],
      ),
    );

    final body = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Center(child: capsule),
    );

    return Positioned(
      top: top,
      left: 0,
      right: 0,
      // 没有动作就整块放行点击：提示还在，用户也能直接点下面的按钮
      child: hasAction
          ? FadeTransition(opacity: _fade, child: body)
          : IgnorePointer(
              child: FadeTransition(opacity: _fade, child: body)),
    );
  }
}
