import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

import '../services/export_service.dart';
import '../services/nutstore_sync.dart';
import '../services/store_service.dart';
import '../theme/app_theme.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/restore_confirm.dart';
import 'sync_settings_page.dart';

/// 数据备份与同步 —— **唯一入口**。
///
/// 以前这些动作散在三个地方（首页「更多」里的跨端同步 / 备份全部数据、
/// 商品页的备份菜单、坚果云设置页里的上传 / 从云端恢复），同一件事好几个门，
/// 用户不知道点哪个才对，也容易重复备份。
///
/// 现在全部收在这一页：
/// - **云端同步**：上传到云端 / 从云端恢复（坚果云；账号配置在 SyncSettingsPage）
/// - **本地文件**：导出备份 / 从文件恢复 / 撤销上次恢复
///
/// 「导出营业额 CSV」「导出商品 CSV」不在这里 —— 那两个是报表导出，不是数据备份。
class BackupSyncPage extends StatefulWidget {
  const BackupSyncPage({super.key});

  @override
  State<BackupSyncPage> createState() => _BackupSyncPageState();
}

class _BackupSyncPageState extends State<BackupSyncPage> {
  final store = StoreService.instance;

  /// 非 null 表示正在执行某个动作（显示进度文案 + 禁用所有按钮）
  String? _busy;

  // ==================== 云端同步（坚果云） ====================

  Future<void> _upload({bool force = false}) async {
    if (_busy != null) return;
    if (!store.syncConfig.isConfigured) {
      _toastErr('还没有配置坚果云账号，请先点「坚果云账号设置」');
      return;
    }
    if (store.products.isEmpty && store.sales.isEmpty && store.credits.isEmpty) {
      _toastErr('本机还没有任何数据，没什么可上传的');
      return;
    }
    setState(() => _busy = '正在上传…');
    var r = await store.syncUpload(force: force);
    if (!mounted) return;

    // 云端那份被别的设备改过 → 先问清楚，别把别人的数据直接覆盖掉
    if (r.needsOverwriteConfirm) {
      setState(() => _busy = null);
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('云端有别人写过的一份'),
          content: Text('${r.message}\n\n'
              '如果先「从云端恢复」，拿到的是那一份；\n'
              '如果继续上传，云端那份会被本机的数据覆盖（不可撤销）。'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: AppTheme.priceRed),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('仍要覆盖云端'),
            ),
          ],
        ),
      );
      if (go != true || !mounted) return;
      setState(() => _busy = '正在上传…');
      r = await store.syncUpload(force: true);
      if (!mounted) return;
    }

    setState(() => _busy = null);
    if (r.ok) {
      _toast('已上传到云端。另一台设备点「从云端恢复」就能拿到这份数据');
    } else {
      _toastErr(r.message, retry: _upload);
    }
  }

  Future<void> _download() async {
    if (_busy != null) return;
    if (!store.syncConfig.isConfigured) {
      _toastErr('还没有配置坚果云账号，请先点「坚果云账号设置」');
      return;
    }
    setState(() => _busy = '正在读取云端备份…');
    try {
      final file = await store.fetchRemote();
      if (!mounted) return;
      setState(() => _busy = null);

      if (file == null) {
        _toastErr('云端还没有备份文件，请先在本机点「上传到云端」');
        return;
      }
      final preview = store.previewBackup(file.content);
      if (preview == null) {
        _toastErr('云端那份文件不是店铺管家的备份，已取消');
        return;
      }
      final when = preview.exportedAt == null
          ? '未记录'
          : preview.exportedAt!.replaceFirst('T', ' ').split('.').first;

      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('从云端恢复'),
          content: Text('云端备份包含：\n'
              '· ${preview.productCount} 个商品\n'
              '· ${preview.dayCount} 天的营业额（共 ${preview.itemCount} 条明细）\n'
              '· ${preview.creditCount} 笔欠账\n'
              '· 云端保存时间：$when\n\n'
              '恢复会用云端的【完全覆盖】本机数据。\n'
              '不用担心：恢复前会自动存一份当前数据，之后可以一键撤销。'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确认恢复'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;

      setState(() => _busy = '正在恢复…');
      var r = await store.applyRemote(file.content);
      if (!mounted) return;
      // 备份缺少本机现有的数据（欠账 / 营业额）：默认拒绝，问过用户再重来
      if (r.needsConfirm) {
        setState(() => _busy = null);
        if (!await confirmRestoreLoss(context, r)) return;
        setState(() => _busy = '正在恢复…');
        r = await store.applyRemote(file.content, allowDataLoss: true);
        if (!mounted) return;
      }
      setState(() => _busy = null);
      if (r.ok) {
        _toast('已从云端恢复：${r.productCount} 个商品、${r.dayCount} 天记录'
            '（如需反悔可到本页「撤销上次恢复」）');
      } else {
        _toastErr('恢复失败：${r.reason}');
      }
    } on SyncException catch (e) {
      if (!mounted) return;
      setState(() => _busy = null);
      _toastErr(e.message, retry: _download);
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = null);
      _toastErr('同步出错：$e', retry: _download);
    }
  }

  void _openSyncSettings() {
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => const SyncSettingsPage()));
  }

  // ==================== 本地备份文件 ====================

  /// 导出备份文件（走系统的「保存 / 分享到」）
  Future<void> _exportBackup() async {
    if (_busy != null) return;
    try {
      final handedOff = await ExportService.exportBackup(store.exportBackup());
      if (!handedOff) {
        // 用户在分享面板里取消了：不能记成「已备份」（否则「N 天没备份」
        // 的提醒会消失，而用户手上其实没有文件）。
        _toastErr('备份没有保存。请重试，并在分享面板里选「保存到文件」',
            retry: _exportBackup);
        return;
      }
      store.markBackedUp();
      _toast('备份已导出，请把这个文件保存好');
    } catch (_) {
      _toastErr('备份没成功，请检查手机存储空间后重试', retry: _exportBackup);
    }
  }

  /// 从备份文件恢复：选文件 → 预览内容 → 二次确认 → 恢复（可撤销）
  Future<void> _restoreFromFile() async {
    if (_busy != null) return;
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.any,
        withData: true,
      );
      // 用 first 而不是 single：多选 / 空选时 single 会抛异常，
      // 而这里被 catch 成「文件读不出来」，会把用户引到错误的方向。
      final files = result?.files;
      if (files == null || files.isEmpty) return;
      final bytes = files.first.bytes;
      if (bytes == null) return;
      final text = utf8.decode(bytes, allowMalformed: true);

      final preview = store.previewBackup(text);
      if (preview == null) {
        _toastErr('这不是店铺管家的备份文件，请重新选择');
        return;
      }
      if (!mounted) return;

      final when = preview.exportedAt == null
          ? '未记录'
          : preview.exportedAt!.replaceFirst('T', ' ').split('.').first;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('确认恢复'),
          content: Text('这份备份包含：\n'
              '· ${preview.productCount} 个商品\n'
              '· ${preview.dayCount} 天的营业额（共 ${preview.itemCount} 条明细）\n'
              '· 导出时间：$when\n\n'
              '恢复会用上面的内容【完全覆盖】现在的数据。\n'
              '不用担心选错：恢复前会自动存一份当前数据，之后可以一键撤销。'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
              style:
                  FilledButton.styleFrom(backgroundColor: AppTheme.priceRed),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确认恢复'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;

      var r = await store.importBackup(text);
      if (!mounted) return;
      // 备份缺少本机现有的数据（欠账 / 营业额）：默认拒绝，问过用户再重来
      if (r.needsConfirm) {
        if (!await confirmRestoreLoss(context, r)) return;
        r = await store.importBackup(text, allowDataLoss: true);
        if (!mounted) return;
      }
      if (!r.ok) {
        _toastErr('恢复失败：${r.reason}');
        return;
      }
      final skipped = r.skipped > 0 ? '，跳过 ${r.skipped} 条坏数据' : '';
      _toastErr('恢复完成：${r.productCount} 个商品、${r.dayCount} 天记录$skipped'
          '（如需反悔可点「撤销上次恢复」）');
    } catch (_) {
      _toastErr('文件读不出来，请确认选的是备份文件（.json）');
    }
  }

  /// 撤销上一次恢复
  Future<void> _undoRestore() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('撤销恢复'),
        content: const Text('将数据还原成上一次恢复之前的样子。确定吗？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('撤销恢复')),
        ],
      ),
    );
    if (ok != true) return;
    final done = await store.undoLastRestore();
    if (!mounted) return;
    if (done) {
      _toast('已恢复到上一次恢复之前的状态');
    } else {
      _toastErr('恢复之前没有可用的快照，无法撤销');
    }
  }

  // ==================== 提示 ====================

  void _toast(String msg) => showToast(context, msg, seconds: 5);

  void _toastErr(String msg, {Future<void> Function()? retry}) =>
      showToastErr(context, msg, retry: retry, seconds: 7);

  // ==================== UI ====================

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppTheme.background,
      appBar: AppBar(title: const Text('备份与同步')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          _statusCard(),
          if (_busy != null) ...[
            const SizedBox(height: 12),
            _busyBar(),
          ],
          const SizedBox(height: 16),
          _section(
            title: '云端同步（坚果云）',
            subtitle: kIsWeb
                ? '网页版受浏览器限制，无法直连坚果云 —— 请在手机 App 上同步 '
                    '（数据仍可通过下面的「导出备份」手动搬运）'
                : '手机和电脑共用一个坚果云账号：这边传上去，那边恢复下来',
            children: [
              if (!kIsWeb) _syncConfigRow(),
              _actionTile(
                icon: Icons.cloud_upload_outlined,
                title: '上传到云端（本机 → 云端）',
                subtitle: '把现在这台手机上的数据传到坚果云',
                onTap: kIsWeb ? null : _upload,
              ),
              _actionTile(
                icon: Icons.cloud_download_outlined,
                title: '从云端恢复（云端 → 本机）',
                subtitle: '用坚果云上的那份覆盖本机（恢复前会自动留底，可撤销）',
                onTap: kIsWeb ? null : _download,
              ),
            ],
          ),
          const SizedBox(height: 16),
          _section(
            title: '本地备份文件',
            subtitle: '导出一个 .json 文件存到手机 / 发给自己；换机、重装时用它恢复',
            children: [
              _actionTile(
                icon: Icons.save_alt,
                title: '导出备份文件',
                subtitle: '全部商品、分类、营业额、欠账打包成一个文件',
                onTap: _exportBackup,
              ),
              _actionTile(
                icon: Icons.restore_page_outlined,
                title: '从文件恢复',
                subtitle: '选一份之前导出的 .json 备份',
                onTap: _restoreFromFile,
              ),
              if (store.hasRestoreSnapshot)
                _actionTile(
                  icon: Icons.undo,
                  title: '撤销上次恢复',
                  subtitle: '还原成上一次恢复之前的样子',
                  onTap: _undoRestore,
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// 顶部状态：当前有多少数据 + 上次备份 / 同步的时间
  Widget _statusCard() {
    String ago(DateTime? t) {
      if (t == null) return '从未';
      final d = DateTime.now().difference(t);
      if (d.inMinutes < 1) return '刚刚';
      if (d.inHours < 1) return '${d.inMinutes} 分钟前';
      if (d.inDays < 1) return '${d.inHours} 小时前';
      return '${d.inDays} 天前';
    }

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: AppTheme.cardDecoration,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('本机数据', style: AppTheme.sectionTitle),
          const SizedBox(height: 6),
          Text(
            '${store.products.length} 个商品 · ${store.sales.length} 天营业额记录 · '
            '${store.credits.length} 笔欠账',
            style: TextStyle(fontSize: AppTheme.fontCaption, color: AppTheme.textSecondary),
          ),
          const SizedBox(height: 12),
          _infoLine('上次备份', ago(store.lastBackupAt)),
          if (!kIsWeb) _infoLine('上次云端同步', ago(store.lastSyncAt)),
        ],
      ),
    );
  }

  Widget _infoLine(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Row(
        children: [
          Text(label,
              style: TextStyle(
                  fontSize: AppTheme.fontCaption, color: AppTheme.textSecondary)),
          const Spacer(),
          Text(value,
              style: TextStyle(
                  fontSize: AppTheme.fontCaption,
                  color: AppTheme.textPrimary,
                  fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }

  Widget _busyBar() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: AppTheme.orangeSurface,
        borderRadius: BorderRadius.circular(AppTheme.radiusSmall),
      ),
      child: Row(
        children: [
          const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2)),
          const SizedBox(width: 10),
          Text(_busy!,
              style: TextStyle(
                  fontSize: AppTheme.fontCaption, color: AppTheme.primaryText)),
        ],
      ),
    );
  }

  /// 坚果云账号状态 + 进入配置页的入口
  Widget _syncConfigRow() {
    final c = store.syncConfig;
    final ok = c.isConfigured;
    return InkWell(
      onTap: _openSyncSettings,
      borderRadius: BorderRadius.circular(AppTheme.radiusSmall),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          children: [
            Icon(ok ? Icons.verified_outlined : Icons.settings_outlined,
                size: 18,
                color: ok ? AppTheme.success : AppTheme.textSecondary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                ok ? '坚果云账号：${c.account}' : '还没配置坚果云账号',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: AppTheme.fontLabel,
                    color: ok ? AppTheme.textPrimary : AppTheme.textSecondary),
              ),
            ),
            Text('设置',
                style: TextStyle(
                    fontSize: AppTheme.fontCaption, color: AppTheme.primaryText)),
            Icon(Icons.chevron_right, size: 16, color: AppTheme.primaryText),
          ],
        ),
      ),
    );
  }

  Widget _section({
    required String title,
    required String subtitle,
    required List<Widget> children,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 6),
          child: Text(title, style: AppTheme.sectionTitle),
        ),
        Container(
          decoration: AppTheme.cardDecoration,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Text(subtitle,
                    style: TextStyle(
                        fontSize: AppTheme.fontCaption,
                        color: AppTheme.textSecondary)),
              ),
              ...children,
            ],
          ),
        ),
      ],
    );
  }

  Widget _actionTile({
    required IconData icon,
    required String title,
    required String subtitle,
    VoidCallback? onTap,
  }) {
    final disabled = onTap == null || _busy != null;
    return InkWell(
      onTap: disabled ? null : onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Icon(icon,
                size: 22,
                color: disabled ? AppTheme.textSecondary : AppTheme.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      style: TextStyle(
                          fontSize: AppTheme.fontBody,
                          color: disabled
                              ? AppTheme.textSecondary
                              : AppTheme.textPrimary)),
                  const SizedBox(height: 2),
                  Text(subtitle,
                      style: TextStyle(
                          fontSize: AppTheme.fontCaption,
                          color: AppTheme.textSecondary)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
