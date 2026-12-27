//! Resolves an app name or bundle ID requested by the agent into an iPhone bundle ID
//! so `ohmydive-phone` can launch it directly over CoreDevice (~60 ms) instead of
//! driving Home + Spotlight + paste + Enter (~5.5 s).

use mirror_input::AppInfo;

/// Common Apple built-in and widely used apps for zero-wait launch before the
/// background catalog finishes loading (or when an alias differs from the device locale).
const ALIASES: &[(&str, &str)] = &[
    // Apple system apps (zh-Hans + en)
    ("设置", "com.apple.Preferences"),
    ("settings", "com.apple.Preferences"),
    ("safari", "com.apple.mobilesafari"),
    ("safari浏览器", "com.apple.mobilesafari"),
    ("浏览器", "com.apple.mobilesafari"),
    ("照片", "com.apple.mobileslideshow"),
    ("相册", "com.apple.mobileslideshow"),
    ("photos", "com.apple.mobileslideshow"),
    ("相机", "com.apple.camera"),
    ("camera", "com.apple.camera"),
    ("信息", "com.apple.MobileSMS"),
    ("短信", "com.apple.MobileSMS"),
    ("messages", "com.apple.MobileSMS"),
    ("电话", "com.apple.mobilephone"),
    ("phone", "com.apple.mobilephone"),
    ("备忘录", "com.apple.mobilenotes"),
    ("notes", "com.apple.mobilenotes"),
    ("日历", "com.apple.mobilecal"),
    ("calendar", "com.apple.mobilecal"),
    ("时钟", "com.apple.mobiletimer"),
    ("clock", "com.apple.mobiletimer"),
    ("天气", "com.apple.weather"),
    ("weather", "com.apple.weather"),
    ("计算器", "com.apple.calculator"),
    ("calculator", "com.apple.calculator"),
    ("地图", "com.apple.Maps"),
    ("苹果地图", "com.apple.Maps"),
    ("maps", "com.apple.Maps"),
    ("appstore", "com.apple.AppStore"),
    ("应用商店", "com.apple.AppStore"),
    ("邮件", "com.apple.mobilemail"),
    ("mail", "com.apple.mobilemail"),
    ("音乐", "com.apple.Music"),
    ("music", "com.apple.Music"),
    ("提醒事项", "com.apple.reminders"),
    ("reminders", "com.apple.reminders"),
    ("文件", "com.apple.DocumentsApp"),
    ("files", "com.apple.DocumentsApp"),
    ("快捷指令", "com.apple.shortcuts"),
    ("shortcuts", "com.apple.shortcuts"),
    ("通讯录", "com.apple.MobileAddressBook"),
    ("contacts", "com.apple.MobileAddressBook"),
    ("健康", "com.apple.Health"),
    ("health", "com.apple.Health"),
    ("钱包", "com.apple.Passbook"),
    ("wallet", "com.apple.Passbook"),
    ("指南针", "com.apple.compass"),
    ("compass", "com.apple.compass"),
    ("语音备忘录", "com.apple.VoiceMemos"),
    ("voicememos", "com.apple.VoiceMemos"),
    ("股市", "com.apple.stocks"),
    ("stocks", "com.apple.stocks"),
    ("图书", "com.apple.iBooks"),
    ("books", "com.apple.iBooks"),
    ("facetime", "com.apple.facetime"),
    ("facetime通话", "com.apple.facetime"),
    ("查找", "com.apple.findmy"),
    ("findmy", "com.apple.findmy"),
    ("翻译", "com.apple.Translate"),
    ("translate", "com.apple.Translate"),
    // Popular third-party apps
    ("微信", "com.tencent.xin"),
    ("wechat", "com.tencent.xin"),
    ("企业微信", "com.tencent.ww"),
    ("wecom", "com.tencent.ww"),
    ("qq", "com.tencent.mqq"),
    ("腾讯会议", "com.tencent.meeting"),
    ("voovmeeting", "com.tencent.meeting"),
    ("腾讯视频", "com.tencent.live4iphone"),
    ("qq音乐", "com.tencent.QQMusic"),
    ("支付宝", "com.alipay.iphoneclient"),
    ("alipay", "com.alipay.iphoneclient"),
    ("抖音", "com.ss.iphone.ugc.Aweme"),
    ("douyin", "com.ss.iphone.ugc.Aweme"),
    ("小红书", "com.xingin.discover"),
    ("rednote", "com.xingin.discover"),
    ("美团", "com.meituan.imeituan"),
    ("美团外卖", "com.meituan.itakeaway"),
    ("淘宝", "com.taobao.taobao"),
    ("taobao", "com.taobao.taobao"),
    ("京东", "com.360buy.jdmobile"),
    ("高德地图", "com.autonavi.amap"),
    ("高德", "com.autonavi.amap"),
    ("百度地图", "com.baidu.map"),
    ("飞书", "com.bytedance.ee.lark"),
    ("lark", "com.bytedance.ee.lark"),
    ("钉钉", "com.laiwang.DingTalk"),
    ("dingtalk", "com.laiwang.DingTalk"),
    ("哔哩哔哩", "tv.danmaku.bilianime"),
    ("b站", "tv.danmaku.bilianime"),
    ("bilibili", "tv.danmaku.bilianime"),
    ("网易云音乐", "com.netease.cloudmusic"),
    ("知乎", "com.zhihu.ios"),
    ("微博", "com.sina.weibo"),
    ("携程", "ctrip.wireless"),
    ("携程旅行", "ctrip.wireless"),
    ("滴滴出行", "com.xiaojukeji.didi"),
    ("滴滴", "com.xiaojukeji.didi"),
    ("拼多多", "com.xunmeng.pinduoduo"),
    ("饿了么", "me.ele.ios.eleme"),
    ("大众点评", "com.dianping.dpscope"),
    ("chrome", "com.google.chrome.ios"),
    ("youtube", "com.google.ios.youtube"),
    ("gmail", "com.google.Gmail"),
    ("spotify", "com.spotify.client"),
    ("telegram", "ph.telegra.Telegraph"),
    ("whatsapp", "net.whatsapp.WhatsApp"),
    ("slack", "com.tinyspeck.chatlyio"),
    ("notion", "notion.id"),
    ("x", "com.atebits.Tweetie2"),
    ("twitter", "com.atebits.Tweetie2"),
];

pub fn normalize(raw: &str) -> String {
    raw.chars()
        .filter(|c| {
            !c.is_whitespace()
                && !matches!(
                    c,
                    '\u{200e}' | '\u{200f}' | '\u{feff}' | '-' | '_' | '·' | '•' | '「' | '」' | '"' | '\''
                )
        })
        .flat_map(char::to_lowercase)
        .collect()
}

pub fn looks_like_bundle_id(raw: &str) -> bool {
    let trimmed = raw.trim();
    trimmed.contains('.')
        && !trimmed.contains(char::is_whitespace)
        && trimmed
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_'))
}

pub fn known_bundle_id(query: &str) -> Option<&'static str> {
    let norm = normalize(query);
    if norm.is_empty() {
        return None;
    }
    ALIASES
        .iter()
        .find_map(|(alias, bundle_id)| (*alias == norm).then_some(*bundle_id))
}

/// Resolves `query` against the live installed app catalog from the phone.
/// Always checks the device's own installed apps first (exact bundle ID, exact localized name,
/// known alias verified in catalog, then unambiguous prefix/substring matches).
pub fn resolve<'a>(query: &str, catalog: &'a [AppInfo]) -> Option<&'a str> {
    let trimmed = query.trim();
    if trimmed.is_empty() {
        return None;
    }
    // 1. Exact bundle ID match in catalog.
    if let Some(app) = catalog
        .iter()
        .find(|app| app.id.eq_ignore_ascii_case(trimmed))
    {
        return Some(&app.id);
    }

    let norm = normalize(trimmed);
    if norm.is_empty() {
        return None;
    }

    // 2. Exact normalized localized display name match.
    if let Some(app) = catalog.iter().find(|app| normalize(&app.name) == norm) {
        return Some(&app.id);
    }

    // 3. Built-in alias whose bundle ID exists in this phone's catalog.
    if let Some(alias_id) = known_bundle_id(&norm)
        && let Some(app) = catalog
            .iter()
            .find(|app| app.id.eq_ignore_ascii_case(alias_id))
    {
        return Some(&app.id);
    }

    // 4. Unambiguous prefix match (e.g. "Safari" matching "Safari 浏览器").
    let prefix_matches: Vec<&AppInfo> = catalog
        .iter()
        .filter(|app| normalize(&app.name).starts_with(&norm))
        .collect();
    if prefix_matches.len() == 1 {
        return Some(&prefix_matches[0].id);
    }

    // 5. Unambiguous substring match (require >= 2 chars to avoid single-letter collisions).
    if norm.chars().count() >= 2 {
        let contains_matches: Vec<&AppInfo> = catalog
            .iter()
            .filter(|app| normalize(&app.name).contains(&norm))
            .collect();
        if contains_matches.len() == 1 {
            return Some(&contains_matches[0].id);
        }
    }

    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn app(name: &str, id: &str) -> AppInfo {
        AppInfo {
            name: name.into(),
            id: id.into(),
            version: None,
            system: false,
        }
    }

    #[test]
    fn resolves_exact_name_bundle_id_alias_and_unique_prefix() {
        let catalog = vec![
            app("设置", "com.apple.Preferences"),
            app("Safari 浏览器", "com.apple.mobilesafari"),
            app("微信", "com.tencent.xin"),
            app("企业微信", "com.tencent.ww"),
            app("Demo", "com.example.demo"),
        ];
        assert_eq!(resolve("设置", &catalog), Some("com.apple.Preferences"));
        assert_eq!(resolve("Settings", &catalog), Some("com.apple.Preferences"));
        assert_eq!(resolve("com.tencent.xin", &catalog), Some("com.tencent.xin"));
        assert_eq!(resolve("WeChat", &catalog), Some("com.tencent.xin"));
        assert_eq!(resolve("Safari", &catalog), Some("com.apple.mobilesafari"));
        assert_eq!(resolve("demo", &catalog), Some("com.example.demo"));
        // Exact match wins even when another app contains the same substring.
        assert_eq!(resolve("微信", &catalog), Some("com.tencent.xin"));
        assert_eq!(resolve("不存在的App", &catalog), None);
    }

    #[test]
    fn catalog_exact_name_wins_over_builtin_alias_for_simulated_phone() {
        let sim_catalog = vec![
            app("Demo", "com.example.demo"),
            app("Settings", "com.example.settings"),
            app("Shop", "com.example.shop"),
        ];
        assert_eq!(
            resolve("Settings", &sim_catalog),
            Some("com.example.settings")
        );
    }

    #[test]
    fn ambiguous_substring_returns_none() {
        let catalog = vec![
            app("腾讯视频", "com.tencent.live4iphone"),
            app("腾讯会议", "com.tencent.meeting"),
        ];
        assert_eq!(resolve("腾讯", &catalog), None);
    }
}
