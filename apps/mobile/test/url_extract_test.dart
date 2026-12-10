import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/stream_resolver.dart';

void main() {
group('extractFirstUrl 从分享文案里截网址', () {
test('B站整段分享文案（标题汉字 + 链接 + 复制提示）', () {
const share =
'某某演唱会现场 https://www.bilibili.com/video/BV1GJ411x7h7/?share_source=copy_web&vd_source=abc 复制此链接，打开哔哩哔哩APP';
expect(
extractFirstUrl(share),
'https://www.bilibili.com/video/BV1GJ411x7h7/?share_source=copy_web&vd_source=abc',
);
});

test('b23.tv 短链后紧跟中文逗号', () {
expect(
extractFirstUrl('这个视频太逗了 https://b23.tv/aBc123，快去看'),
'https://b23.tv/aBc123',
);
});

test('链接后紧跟中文句号', () {
expect(
extractFirstUrl('看这个：https://youtu.be/zSKxseO-hto。'),
'https://youtu.be/zSKxseO-hto',
);
});

test('干净链接原样返回；尾部 ASCII 标点残留被去掉', () {
expect(extractFirstUrl('https://example.com/a.m3u8'),
'https://example.com/a.m3u8');
expect(extractFirstUrl('(https://example.com/a.mp4)'),
'https://example.com/a.mp4');
});

test('没有网址时返回原文 trim 结果，交给后续校验报错', () {
expect(extractFirstUrl(' BV1GJ411x7h7 '), 'BV1GJ411x7h7');
expect(extractFirstUrl(' '), '');
});
});
}
