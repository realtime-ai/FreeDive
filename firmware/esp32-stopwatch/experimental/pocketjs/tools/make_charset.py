#!/usr/bin/env python3
"""Write app/fonts/charset.txt: punctuation the words below and the 2700 most
frequent GB2312 characters, ranked by the word frequencies of a jieba dict.txt.

Usage: make_charset.py <dict.txt>
Source: https://github.com/fxsjy/jieba (MIT), jieba/dict.txt
"""
import collections
import sys
from pathlib import Path

COUNT = 2700
PUNCTUATION = '¥€£°±，。！？；：、“”‘’（）《》【】「」…—·￥％＋－／＝→←↑↓×'
# App names, phone UI and risky actions: always included, whatever their rank.
UI_WORDS = (
    '微信支付宝淘宝天猫抖音快手哔哩小红书微博知乎豆瓣闲鱼拼多多京东美团饿了么滴滴携程钉钉飞书企业微信网易云音乐高德百度地图'
    '设置拨号备忘录相机照片邮件日历提醒事项钱包短信浏览器通讯录快捷指令时钟天气健康文件商店'
    '删除卸载清空格式化抹掉还原重置注销退出登录解绑转账付款支付充值提现退款红包购买下单订阅续费借贷授权允许拒绝'
    '发送撤回转发回复评论点赞收藏关注拉黑屏蔽举报分享复制粘贴剪切撤销编辑保存取消确认返回搜索刷新截屏录屏'
    '密码验证码指纹面容身份证银行卡号码余额账户隐私定位麦克风摄像头通知蓝牙配对热点飞行模式'
    '点击长按双击滑动拖拽缩放手势屏幕键盘输入快捷键靶心校准急停恢复待命执行锁定物理按键放行解除清除继续按住满秒'
)

freq = collections.Counter()
for row in open(sys.argv[1], encoding='utf-8'):
    word, count = row.split()[:2]
    for ch in word:
        if '\u4e00' <= ch <= '\u9fff':
            try:
                ch.encode('gb2312')
            except UnicodeEncodeError:
                continue
            freq[ch] += int(count)
top = [ch for ch, _ in freq.most_common(COUNT)]
out = Path(__file__).resolve().parents[1] / 'app' / 'fonts' / 'charset.txt'
out.write_text(PUNCTUATION + '\n' + ''.join(sorted(set(top) | set(UI_WORDS))) + '\n', encoding='utf-8')
print(f'{len(top)} characters cover {sum(freq[c] for c in top) / sum(freq.values()):.2%} of the weighted text')
