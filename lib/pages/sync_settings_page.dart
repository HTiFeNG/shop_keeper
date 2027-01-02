import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

import '../services/nutstore_sync.dart';
import '../services/store_service.dart';
import '../theme/app_theme.dart';
import '../utils/date_utils.dart' as du;
import '../widgets/app_snackbar.dart';

/// 坚果云同步设置。
///
/// 手机与电脑共用一个坚果云账号：谁改完点一下「上传到云端」，另一端点
/// 「从云端恢复」，数据就过去了 —— 相当于用坚果云当自己的小服务器。
///
/// 同步是**全自动静默**的：打开 App、切回前台、改完数据停顿后都会自动
/// 上传 / 下载（见 StoreService.silentSync），不弹任何提示；本页只负责账号配置、
/// 连接测试和查看上次同步状态。
class SyncSettingsPage extends StatefulWidget {
  const SyncSettingsPage({super.key});

  @override
  State<SyncSettingsPage> createState() => _SyncSettingsPageState();
}

class _SyncSettingsPageState extends State<SyncSettingsPage> {
  final store = StoreService.instance;

  late final TextEditingController _accountCtrl;
  late final TextEditingController _pwdCtrl;
  late final TextEditingController _pathCtrl;

  bool _showPwd = false;
  String? _busy; // 非 null 表示正在执行某个动作（显示进度文案）

  @override
  void initState() {
    super.initState();
    final c = store.syncConfig;
    _accountCtrl = TextEditingController(text: c.account);
    _pwdCtrl = TextEditingController(text: c.appPassword);
    _pathCtrl = TextEditingController(text: c.remotePath);
  }

  @override
  void dispose() {
    _accountCtrl.dispose();
    _pwdCtrl.dispose();
    _pathCtrl.dispose();
    super.dispose();
  }

  void _update(NutstoreConfig c) {
    store.updateSyncConfig(c);
    setState(() {});
  }

  NutstoreConfig get _currentConfig => store.syncConfig.copyWith(
        account: _accountCtrl.text,
        appPassword: _pwdCtrl.text,
        remotePath: _pathCtrl.text,
      );

  // ==================== 动作 ====================

  Future<void> _test() async {
    _update(_currentConfig);
    setState(() => _busy = '正在连接坚果云…');
    final r = await store.testSync();
    if (!mounted) return;
    setState(() => _busy = null);
    r.ok ? _toast(r.message) : _toastErr(r.message);
  }

  // 上传 / 下载 已移到「备份与同步」页（BackupSyncPage）—— 这里只保留
  // 账号配置与连接测试。

  // ==================== 提示 ====================

  // 提示统一走 lib/widgets/app_snackbar.dart（三个页面共用一份实现）。
  // 时长比其余页面略长：这里的信息是一条完整的同步结果，需要读完。
  void _toast(String msg) => showToast(context, msg, seconds: 5);

  void _toastErr(String msg, {Future<void> Function()? retry}) =>
      showToastErr(context, msg, retry: retry, seconds: 7);

  // ==================== UI ====================

  @override
  Widget build(BuildContext context) {
    final configured = _currentConfig.isConfigured;
    return Scaffold(
      backgroundColor: AppTheme.background,
      appBar: AppBar(
        title: const Text('坚果云账号'),
        centerTitle: false,
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
        children: [
          // Web 端浏览器会拦截跨域 WebDAV 请求，同步根本跑不起来。
          // 那就**不要**让用户在这里输入账号和应用密码 —— 否则密码会被
          // 明文写进浏览器 localStorage，为一个永远用不上的功能白白泄露。
          if (kIsWeb) ...[
            _webNotice(),
          ] else ...[
            _statusCard(),
            const SizedBox(height: 12),
            _howToCard(),
            const SizedBox(height: 12),
            _formCard(),
            const SizedBox(height: 12),
            _actionsCard(configured),
          ],
        ],
      ),
    );
  }

  Widget _webNotice() => Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: AppTheme.warningSurface,
          borderRadius: BorderRadius.circular(AppTheme.radiusSmall),
          border: Border.all(color: AppTheme.warningYellow),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.info_outline, size: 20, color: AppTheme.primaryText),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                '网页版受浏览器限制，无法直连坚果云。同步请在手机 App 上操作；'
                '网页端的数据仍可通过「备份文件」手动搬运。',
                style: TextStyle(
                    fontSize: AppTheme.fontCaption,
                    color: AppTheme.textPrimary),
              ),
            ),
          ],
        ),
      );

  Widget _statusCard() {
    final last = store.lastSyncAt;
    final err = store.lastSyncError;
    return Container(
      decoration: AppTheme.cardDecoration,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                err != null ? Icons.cloud_off : Icons.cloud_done_outlined,
                size: 20,
                color: err != null ? AppTheme.priceRed : AppTheme.success,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  err != null ? '上次同步失败' : '同步就绪',
                  style: const TextStyle(
                      fontSize: AppTheme.fontBody, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            last == null
                ? '还没有同步过'
                : '上次同步：${du.dateKey(last)} '
                    '${last.hour.toString().padLeft(2, '0')}:'
                    '${last.minute.toString().padLeft(2, '0')}',
            style: AppTheme.caption,
          ),
          if (err != null) ...[
            const SizedBox(height: 4),
            Text(err,
                style: TextStyle(
                    fontSize: AppTheme.fontCaption,
                    color: AppTheme.priceRed)),
          ],
        ],
      ),
    );
  }

  Widget _howToCard() => Container(
        decoration: AppTheme.cardDecoration,
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.help_outline, size: 20, color: AppTheme.primary),
                SizedBox(width: 8),
                Text('怎么拿到应用密码', style: AppTheme.sectionTitle),
              ],
            ),
            const SizedBox(height: 8),
            ..._steps([
              '用电脑浏览器打开坚果云网页版，登录你的账号',
              '右上角头像 → 账户信息 → 安全选项',
              '找到「第三方应用管理」→ 添加应用，名字随便填（如 店铺管家）',
              '生成后会显示一串密码，复制它，粘到下面的「应用密码」里',
            ]),
            const SizedBox(height: 8),
            Text(
              '注意：这里要的是那串【应用密码】，不是你的坚果云登录密码。'
              '应用密码只给这个 App 用，随时可以在坚果云里删掉，更安全。',
              style: TextStyle(
                  fontSize: AppTheme.fontCaption,
                  color: AppTheme.primaryText),
            ),
          ],
        ),
      );

  List<Widget> _steps(List<String> items) => [
        for (var i = 0; i < items.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 18,
                  height: 18,
                  margin: const EdgeInsets.only(top: 1),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: AppTheme.orangeSurface,
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Text('${i + 1}',
                      style: TextStyle(
                          fontSize: AppTheme.fontMicro,
                          fontWeight: FontWeight.w700,
                          color: AppTheme.primaryText)),
                ),
                const SizedBox(width: 8),
                Expanded(child: Text(items[i], style: AppTheme.caption)),
              ],
            ),
          ),
      ];

  Widget _formCard() {
    final c = store.syncConfig;
    return Container(
      decoration: AppTheme.cardDecoration,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('连接设置', style: AppTheme.sectionTitle),
          const SizedBox(height: 10),
          TextField(
            controller: _accountCtrl,
            keyboardType: TextInputType.emailAddress,
            decoration: const InputDecoration(
              labelText: '坚果云账号',
              hintText: '你注册用的邮箱',
              prefixIcon: Icon(Icons.person_outline),
            ),
            onChanged: (_) => _update(_currentConfig),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _pwdCtrl,
            obscureText: !_showPwd,
            decoration: InputDecoration(
              labelText: '应用密码',
              hintText: '坚果云生成的第三方应用密码',
              prefixIcon: const Icon(Icons.key_outlined),
              suffixIcon: IconButton(
                tooltip: _showPwd ? '隐藏' : '显示',
                icon: Icon(
                    _showPwd ? Icons.visibility_off : Icons.visibility,
                    size: 20),
                onPressed: () => setState(() => _showPwd = !_showPwd),
              ),
            ),
            onChanged: (_) => _update(_currentConfig),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _pathCtrl,
            decoration: const InputDecoration(
              labelText: '云端存放路径',
              hintText: NutstoreConfig.defaultRemotePath,
              prefixIcon: Icon(Icons.folder_outlined),
            ),
            onChanged: (_) => _update(_currentConfig),
          ),
          const SizedBox(height: 4),
          Text('两台设备填一样的路径才能对上同一份数据',
              style: AppTheme.caption),
          Divider(height: 24, color: AppTheme.divider),
          // SwitchListTile 内部是 ListTile，会把水波纹画到最近的 Material 上。
          // 卡片本身是带底色的 DecoratedBox，会挡住水波纹（Flutter 会直接
          // 抛断言），所以给它垫一层透明 Material。
          Material(
            type: MaterialType.transparency,
            child: SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: c.autoSync,
              activeThumbColor: AppTheme.primary,
              title: const Text('自动静默同步',
                  style: TextStyle(fontSize: AppTheme.fontBody)),
              subtitle: Text('打开软件时以云端为准下载覆盖本地；切前台、改完数据后自动同步，不弹提示',
                  style: AppTheme.caption),
              onChanged: (v) => _update(c.copyWith(autoSync: v)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _actionsCard(bool configured) {
    return Container(
      decoration: AppTheme.cardDecoration,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_busy != null) ...[
            Row(
              children: [
                const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 10),
                Expanded(child: Text(_busy!, style: AppTheme.caption)),
              ],
            ),
            const SizedBox(height: 12),
          ],
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              foregroundColor: AppTheme.primaryText,
              side: const BorderSide(color: AppTheme.primary),
              minimumSize: const Size(0, 48),
            ),
            onPressed: (_busy != null || !configured) ? null : _test,
            icon: const Icon(Icons.wifi_tethering, size: 20),
            label: const Text('测试连接', style: TextStyle(fontSize: AppTheme.fontBody)),
          ),
          // 上传 / 从云端恢复 已统一到「备份与同步」页 —— 这个页面只管账号配置，
          // 不再放第二个上传入口（同一件事两个门，用户不知道点哪个）。
          const SizedBox(height: 10),
          Text('上传 / 从云端恢复 请到「备份与同步」页',
              style: AppTheme.caption, textAlign: TextAlign.center),
          if (!configured) ...[
            const SizedBox(height: 8),
            Text('填好账号和应用密码后即可使用',
                style: AppTheme.caption, textAlign: TextAlign.center),
          ],
        ],
      ),
    );
  }
}
