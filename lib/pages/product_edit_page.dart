import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../models/product.dart';
import '../services/ocr_service.dart';
import '../services/store_service.dart';
import '../theme/app_theme.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/ocr_result_sheet.dart';
import '../utils/format.dart';
import '../utils/platform.dart';
import '../widgets/scan_page.dart';

/// 商品编辑页 —— 新增 / 编辑共用。
///
/// - 新增：[product] 为 null，编号自动生成，类别默认不选，可传入 [presetBarcode]
///   （扫码发现无此商品时新建并自动填入条码）。
/// - 编辑：顶部有删除按钮 + 星标收藏开关（常用商品，记账时优先展示）。
class ProductEditPage extends StatefulWidget {
  const ProductEditPage({super.key, this.product, this.presetBarcode});

  final Product? product;
  final String? presetBarcode;

  @override
  State<ProductEditPage> createState() => _ProductEditPageState();
}

class _ProductEditPageState extends State<ProductEditPage> {
  final _formKey = GlobalKey<FormState>();
  final store = StoreService.instance;

  late final bool isEdit = widget.product != null;

  /// 类别：新商品默认不选（null）
  String? _category;

  /// 扫码仅 Android / iOS 显示（判断集中在 lib/utils/platform.dart）
  bool get _canScan => canUseCameraScanner;

  @override
  void initState() {
    super.initState();
    final category = widget.product?.category ?? '';
    _category = category.isEmpty ? null : category;
  }

  late final _nameCtrl = TextEditingController(text: widget.product?.name ?? '');
  late final _brandCtrl =
      TextEditingController(text: widget.product?.brand ?? '');
  late final _barcodeCtrl = TextEditingController(
      text: widget.product?.barcode ?? widget.presetBarcode ?? '');
  late final _wholesaleCtrl = TextEditingController(
      text: widget.product == null ? '' : _fmt(widget.product!.wholesalePrice));
  late final _purchaseCtrl = TextEditingController(
      text: widget.product == null ? '' : _fmt(widget.product!.purchasePrice));
  late final _retailCtrl = TextEditingController(
      text: widget.product == null ? '' : _fmt(widget.product!.retailPrice));

  /// 已成功保存（用于放行返回手势）
  bool _saved = false;

  /// 正在识别文字（按钮转圈，同时防止连点重复识别）
  bool _recognizing = false;

  /// 是否改过任何字段：返回时提醒，避免误划退出丢掉半天输入
  bool get _hasChanges {
    final p = widget.product;
    if (p == null) {
      return _nameCtrl.text.trim().isNotEmpty ||
          _brandCtrl.text.trim().isNotEmpty ||
          _barcodeCtrl.text.trim().isNotEmpty ||
          _wholesaleCtrl.text.trim().isNotEmpty ||
          _purchaseCtrl.text.trim().isNotEmpty ||
          _retailCtrl.text.trim().isNotEmpty;
    }
    return _nameCtrl.text.trim() != p.name ||
        _brandCtrl.text.trim() != p.brand ||
        _barcodeCtrl.text.trim() != p.barcode ||
        _category != (p.category.isEmpty ? null : p.category) ||
        parsePrice(_wholesaleCtrl.text) != p.wholesalePrice ||
        parsePrice(_purchaseCtrl.text) != p.purchasePrice ||
        parsePrice(_retailCtrl.text) != p.retailPrice;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _brandCtrl.dispose();
    _barcodeCtrl.dispose();
    _wholesaleCtrl.dispose();
    _purchaseCtrl.dispose();
    _retailCtrl.dispose();
    super.dispose();
  }

  static String _fmt(double v) => fmtPrice(v);

  // ---------------- 保存 ----------------

  Future<void> _save() async {
    if (!(_formKey.currentState?.validate() ?? false)) return;

    // 零售价为 0 会被记成「0 元卖出」，多半是漏填，先确认一次
    if (parsePrice(_retailCtrl.text) <= 0) {
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('零售价是 0'),
          content: const Text('零售价没填或填成了 0，卖出去会记成 0 元。仍要保存吗？'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('返回修改')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('仍然保存')),
          ],
        ),
      );
      if (go != true) return;
    }

    final product = Product(
      id: widget.product?.id ?? store.nextId(),
      name: _nameCtrl.text.trim(),
      category:
          (_category == null || _category!.isEmpty) ? kCategoryNone : _category!,
      brand: _brandCtrl.text.trim(),
      barcode: _barcodeCtrl.text.trim(),
      wholesalePrice: parsePrice(_wholesaleCtrl.text),
      purchasePrice: parsePrice(_purchaseCtrl.text),
      retailPrice: parsePrice(_retailCtrl.text),
      // 库存已废弃：编辑旧商品时沿用原值，避免抹掉历史数据
      stock: widget.product?.stock ?? 0,
    );

    final ok =
        isEdit ? store.updateProduct(product) : store.addProduct(product);
    if (!ok) {
      // 条码重复会让扫码永远只命中第一个商品，必须挡住
      if (!mounted) return;
      showToastErr(context, '这个条码已经被别的商品用了，请换一个');
      return;
    }

    _saved = true;
    if (!mounted) return;
    showToast(context, '商品信息已保存');
    Navigator.of(context).pop();
  }

  // ---------------- 删除（仅编辑模式） ----------------

  /// 拍照 / 选图 → 离线 OCR → 让用户点选填进名称或品牌。
  ///
  /// **不自动猜哪个是品牌**：包装上的字一大把（品牌、品名、净含量、广告语），
  /// 靠规则猜经常猜错，猜错之后用户还得删掉重打，比手打更麻烦。列出来让他点
  /// 一下就最省事，点错也只是改一个字段。
  Future<void> _recognize() async {
    final picker = ImagePicker();

    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      backgroundColor: AppTheme.cardBackground,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('拍一张'),
              subtitle: const Text('对着商品包装、价签或手写标签'),
              onTap: () => Navigator.pop(ctx, ImageSource.camera),
            ),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('从相册选'),
              subtitle: const Text('挑一张已经拍好的照片'),
              onTap: () => Navigator.pop(ctx, ImageSource.gallery),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (source == null || !mounted) return;

    XFile? file;
    try {
      file = await picker.pickImage(
        source: source,
        // 认字用不着原图：2000px 足够，也能让识别快不少
        maxWidth: 2000,
        imageQuality: 90,
      );
    } catch (_) {
      if (mounted) showToastErr(context, '打不开相机或相册，请检查权限');
      return;
    }
    if (file == null || !mounted) return;

    setState(() => _recognizing = true);
    try {
      final lines = await OcrService.instance.recognizeLines(file.path);
      if (!mounted) return;
      if (lines.isEmpty) {
        showToastErr(context, '没认出文字，换个角度或光线再试');
        return;
      }
      final picked = await OcrResultSheet.show(context, lines);
      if (picked == null || !mounted) return;
      final (text, asBrand) = picked;
      setState(() {
        if (asBrand) {
          _brandCtrl.text = text;
        } else {
          _nameCtrl.text = text;
        }
      });
    } catch (_) {
      if (mounted) showToastErr(context, '识别失败，请重试');
    } finally {
      if (mounted) setState(() => _recognizing = false);
    }
  }

  /// 「记一笔销售」：把该商品预填到首页今天的一行里，并回到首页。
  ///
  /// 用的是**已保存**的商品信息（名称 / 零售价），不是表单里还没保存的改动。
  /// 若表单有未保存的改动，`maybePop` 会走 PopScope 那条「还没保存」提醒 ——
  /// 那是对的，不该让用户以为改动已经生效。
  ///
  /// 不用自己切 Tab：RootPage 监听着 `salePrefill`，一有值就切到首页。
  void _quickSale() {
    final p = widget.product;
    if (p == null) return;
    store.requestPrefill(p.id);
    Navigator.of(context).maybePop();
  }

  Future<void> _delete() async {
    final p = widget.product!;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除商品'),
        content: Text('确定删除「${p.name}」吗？此操作不可恢复。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppTheme.priceRed),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      store.deleteProduct(p.id);
      if (mounted) Navigator.of(context).pop();
    }
  }

  /// 扫码获取条码，自动填入条码栏
  Future<void> _scanBarcode() async {
    final code = await Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => const ScanPage()));
    if (code is String && code.isNotEmpty && mounted) {
      setState(() => _barcodeCtrl.text = code);
    }
  }

  // ---------------- UI ----------------

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // 有未保存改动时拦一下返回（Android 返回键 / 侧滑手势）
      canPop: _saved || !_hasChanges,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        // 先取好 Navigator，避免 await 之后再碰 context
        final navigator = Navigator.of(context);
        final leave = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('还没保存'),
            content: const Text('这个商品的修改还没保存，确定离开吗？'),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('继续编辑')),
              FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('放弃修改')),
            ],
          ),
        );
        if (leave == true) navigator.pop();
      },
      child: Scaffold(
      backgroundColor: AppTheme.background,
      appBar: AppBar(
        title: Text(isEdit ? '编辑商品' : '新增商品'),
        actions: [
          if (isEdit)
            IconButton(
              tooltip: '删除商品',
              icon:
                  Icon(Icons.delete_outline, color: AppTheme.priceRed),
              onPressed: _delete,
            ),
          TextButton(
            onPressed: _save,
            child: const Text('保存', style: TextStyle(fontSize: AppTheme.fontCardTitle)),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            // 编辑已有商品时给一个显眼的「记一笔」入口。
            // 放在最上面而不是塞进 AppBar：那边已经有删除 + 保存两个动作，
            // 再加会很挤；整宽按钮一眼就能看到。
            if (isEdit) ...[
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _quickSale,
                  icon: const Icon(Icons.point_of_sale, size: 20),
                  label: const Text('记一笔销售'),
                ),
              ),
              const SizedBox(height: 12),
            ],
            _card(children: [
              _readonlyRow('编号',
                  isEdit ? widget.product!.id : '${store.peekNextId()}（自动生成）'),
            ]),
            const SizedBox(height: 12),
            _card(children: [
              // 识别入口放最上面：「打名字和品牌」正是这一步最烦的事
              if (canUseOcr) ...[
                InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: _recognizing ? null : _recognize,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 10),
                    decoration: BoxDecoration(
                      color: AppTheme.orangeSurface,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                          color: AppTheme.primary.withValues(alpha: 0.28)),
                    ),
                    child: Row(
                      children: [
                        if (_recognizing)
                          const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        else
                          Icon(Icons.document_scanner_outlined,
                              size: 18, color: AppTheme.primary),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _recognizing
                                ? '正在认字…'
                                : '打名字太慢？拍一下，让 App 帮你认',
                            style: TextStyle(
                                fontSize: AppTheme.fontCaption,
                                color: AppTheme.primaryText),
                          ),
                        ),
                        if (!_recognizing)
                          Icon(Icons.chevron_right,
                              size: 18, color: AppTheme.primary),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
              ],
              _label('商品名称', required: true),
              TextFormField(
                controller: _nameCtrl,
                decoration: _deco(hint: '请输入商品名称'),
                autofocus: !isEdit,
                textInputAction: TextInputAction.next,
                validator: (v) =>
                    (v == null || v.trim().isEmpty) ? '请输入商品名称' : null,
              ),
              const SizedBox(height: 16),
              _label('类别'),
              _categoryDropdown(),
              const SizedBox(height: 16),
              _label('品牌'),
              TextFormField(
                  controller: _brandCtrl, decoration: _deco(hint: '请输入品牌')),
              const SizedBox(height: 16),
              _label('条码'),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextFormField(
                      controller: _barcodeCtrl,
                      decoration: _deco(
                          hint: _canScan ? '请输入或扫描条码' : '请输入条码'),
                      keyboardType: TextInputType.number,
                      inputFormatters: [
                        FilteringTextInputFormatter.deny(RegExp(r'\s')),
                      ],
                    ),
                  ),
                  if (_canScan) ...[
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 52,
                      height: 48,
                      child: IconButton(
                        tooltip: '扫描条码',
                        style: IconButton.styleFrom(
                          backgroundColor: AppTheme.primary,
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8)),
                        ),
                        icon: const Icon(Icons.qr_code_scanner, size: 22),
                        onPressed: _scanBarcode,
                      ),
                    ),
                  ],
                ],
              ),
            ]),
            const SizedBox(height: 12),
            _card(children: [
              _label('批发价'),
              _priceField(_wholesaleCtrl),
              const SizedBox(height: 16),
              _label('参考进价'),
              _priceField(_purchaseCtrl),
              const SizedBox(height: 16),
              _label('零售价'),
              _priceField(_retailCtrl),
            ]),
            if (isEdit) ...[
              const SizedBox(height: 12),
              _favoriteCard(),
            ],
            const SizedBox(height: 32),
          ],
        ),
      ),
      ),
    );
  }

  /// 星标收藏开关：点亮后进入「常用商品」，记账时优先展示、首页快捷条一键添加
  Widget _favoriteCard() {
    final p = widget.product!;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      decoration: AppTheme.cardDecoration,
      // 卡片底色同样会挡住 ListTile 的水波纹，按官方建议垫一层透明 Material
      child: Material(
        type: MaterialType.transparency,
        child: ListTile(
        contentPadding: EdgeInsets.zero,
        leading: Icon(
          p.isFavorite ? Icons.star : Icons.star_border,
          color: p.isFavorite
              ? AppTheme.chartPeak
              : AppTheme.textSecondary,
          size: 28,
        ),
        title: const Text('常用商品（星标）',
            style: TextStyle(fontSize: AppTheme.fontBody, fontWeight: FontWeight.w600)),
        subtitle: const Text('点亮后记账时优先展示，首页可一键添加',
            style: TextStyle(fontSize: AppTheme.fontCaption)),
        trailing: Switch(
          value: p.isFavorite,
          activeThumbColor: AppTheme.chartPeak,
          onChanged: (_) {
            store.toggleFavorite(p.id);
            setState(() {}); // 刷新开关与图标
          },
        ),
        onTap: () {
          store.toggleFavorite(p.id);
          setState(() {});
        },
        ),
      ),
    );
  }

  /// 类别下拉：选项 = 分类 + 未分类（商品类别可能因删除大类而不在分类栏中，也要兜底列出）
  Widget _categoryDropdown() {
    final options = <String>{...store.categories, kCategoryNone}.toList();
    final current = _category;
    if (current != null && current.isNotEmpty && !options.contains(current)) {
      options.add(current);
    }
    return DropdownButtonFormField<String>(
      initialValue: (current != null && current.isNotEmpty) ? current : null,
      isExpanded: true,
      decoration: _deco(hint: '请选择类别'),
      items: options
          .map((c) => DropdownMenuItem(
              value: c, child: Text(c, overflow: TextOverflow.ellipsis)))
          .toList(),
      onChanged: (v) => setState(() => _category = v),
    );
  }

  Widget _priceField(TextEditingController ctrl) => TextFormField(
        controller: ctrl,
        decoration: _deco(hint: '0.00'),
        keyboardType:
            const TextInputType.numberWithOptions(decimal: true, signed: false),
        textInputAction: TextInputAction.next,
        inputFormatters: [
          FilteringTextInputFormatter.allow(RegExp(r'[0-9.]')),
        ],
        // "1.2.3"、"12元" 这类输入会被 parsePrice 归 0；旧实现没有校验，
        // 会静默存成 ¥0 还提示「已保存」。这里直接拦住。
        validator: (v) {
          final s = (v ?? '').trim();
          if (s.isEmpty) return null; // 留空按 0 处理
          final n = double.tryParse(s);
          if (n == null || !n.isFinite || n < 0) return '请填数字金额，如 3.50';
          return null;
        },
      );

  // ---------------- 基础组件 ----------------

  Widget _card({required List<Widget> children}) => Container(
        padding: const EdgeInsets.all(16),
        decoration: AppTheme.cardDecoration,
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
      );

  Widget _label(String text, {bool required = false}) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: RichText(
          text: TextSpan(
            text: text,
            style: TextStyle(
                fontSize: AppTheme.fontLabel,
                color: AppTheme.textSecondary,
                fontWeight: FontWeight.w500),
            children: required
                ? [
                    TextSpan(
                        text: ' *',
                        style: TextStyle(color: AppTheme.priceRed))
                  ]
                : null,
          ),
        ),
      );

  Widget _readonlyRow(String label, String value) => Row(
        children: [
          Text(label,
              style:
                  TextStyle(fontSize: AppTheme.fontLabel, color: AppTheme.textSecondary)),
          const Spacer(),
          Text(value,
              style:
                  TextStyle(fontSize: AppTheme.fontLabel, color: AppTheme.textSecondary)),
        ],
      );

  InputDecoration _deco({String? hint}) => InputDecoration(
        hintText: hint,
        filled: true,
        fillColor: AppTheme.background,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: AppTheme.divider),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: AppTheme.divider),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: AppTheme.primary, width: 1.5),
        ),
      );
}
