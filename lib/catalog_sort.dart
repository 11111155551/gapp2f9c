import 'package:lpinyin/lpinyin.dart';

String normalizedSearchText(String text) {
  final value = String.fromCharCodes(
    text.runes.map(
      (rune) => rune >= 0xff01 && rune <= 0xff5e ? rune - 0xfee0 : rune,
    ),
  );
  return value.toLowerCase().replaceAll(
    RegExp(r'[\s\u3000，。！？、：；·「」『』（）【】《》“”‘’.,!?:;\-_/()\[\]{}]+'),
    '',
  );
}

bool matchesTitle(String title, String query) {
  final term = normalizedSearchText(query);
  if (term.isEmpty) return true;
  final text = normalizedSearchText(title);
  if (text.contains(term)) return true;
  try {
    return PinyinHelper.getShortPinyin(text).toLowerCase().contains(term);
  } on PinyinException {
    return false;
  }
}
