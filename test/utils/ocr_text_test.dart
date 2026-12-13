// OCR 结果的文本规整：全角转换、装饰符号清理、噪声行过滤。
import 'package:flutter_test/flutter_test.dart';
import 'package:shop_keeper/utils/ocr_text.dart';

void main() {
  group('normalizeOcrLine', () {
    test('全角字母和数字转半角', () {
      expect(normalizeOcrLine('５５０ｍｌ'), '550ml');
      expect(normalizeOcrLine('净含量：５５０ＭＬ'), '净含量:550ML');
    });

    test('清掉首尾的装饰符号，中间的不动', () {
      expect(normalizeOcrLine('·农夫山泉·'), '农夫山泉');
      expect(normalizeOcrLine('— 饮用天然水 —'), '饮用天然水');
      expect(normalizeOcrLine('| 康师傅 |'), '康师傅');
      // 中间的「·」要保留：它是「净含量·550ml」的一部分
      expect(normalizeOcrLine('净含量·550ml'), '净含量·550ml');
    });

    test('压缩连续空白（半角空格、全角空格、换行）', () {
      expect(normalizeOcrLine('农夫   山泉'), '农夫 山泉');
      expect(normalizeOcrLine('农夫\u3000\u3000山泉'), '农夫 山泉');
      expect(normalizeOcrLine('  农夫山泉  '), '农夫山泉');
    });

    test('整行只有符号时归空', () {
      expect(normalizeOcrLine('———'), '');
      expect(normalizeOcrLine('· · ·'), '');
    });

    test('中文全角冒号转半角（键盘打出来的和包装印的能对上）', () {
      expect(normalizeOcrLine('净含量：550ml'), '净含量:550ml');
    });
  });

  group('isUsefulOcrLine', () {
    test('正常商品文字保留', () {
      expect(isUsefulOcrLine('农夫山泉'), isTrue);
      expect(isUsefulOcrLine('550ml'), isTrue);
      expect(isUsefulOcrLine('NONGFU SPRING'), isTrue);
      expect(isUsefulOcrLine('净含量:550ml'), isTrue);
    });

    test('单字符丢弃（多是图标/噪点误识别）', () {
      expect(isUsefulOcrLine('A'), isFalse);
      expect(isUsefulOcrLine('水'), isFalse);
    });

    test('超过 40 字丢弃（多是几行文字粘连成一段）', () {
      expect(isUsefulOcrLine('农' * 41), isFalse);
      expect(isUsefulOcrLine('农' * 40), isTrue);
    });

    test('纯符号丢弃（框线之类）', () {
      expect(isUsefulOcrLine('———'), isFalse);
      expect(isUsefulOcrLine('···'), isFalse);
      expect(isUsefulOcrLine('| |'), isFalse);
    });
  });
}
