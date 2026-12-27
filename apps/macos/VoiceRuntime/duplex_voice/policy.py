"""Decide locally who has the floor. Times are counts of 32 ms input frames."""

from dataclasses import dataclass
import re


@dataclass(frozen=True)
class Timing:
    onset: int = 3
    asr_chunk: int = 16
    asr_tail: int = 4
    first: int = 8
    medium: int = 18  # 320 ms after first
    uncertain: int = 33  # 800 ms after first
    nudge: int = 94
    expire: int = 469
    probe: int = 16
    quick_p: float = 0.90
    medium_p: float = 0.60
    low_p: float = 0.20
    take_p: float = 0.72
    speculative_stable_ms: int = 180
    speculative_cooldown_ms: int = 400
    speculative_max_per_turn: int = 2
    speculative_done_p: float = 0.45
    speculative_min_chars: int = 4


TIMING = Timing()
STOP = {
    "停",
    "停下",
    "停一下",
    "别说了",
    "先停一下",
    "停止",
    "等一下",
    "安静",
    "暂停",
    "打住",
    "等会",
    "等一等",
    "你先别说",
    "先别说",
    "稍等",
    "让我想想",
    "让我想一下",
    "我还没说完",
    "先别打断我",
}
STOP_LEAD = re.compile(
    r"^(?:呃+|嗯+|啊+|哦+|噢+|哎+|诶+|喂+|那个|这个|好吧|好了|好|那|"
    r"麻烦你|请|帮我|给我|替我|先|赶紧|赶快|马上|立刻|立即|现在|快|快点)+"
)
STOP_TAIL = re.compile(r"(?:一下|一下子|吧|了|啊|呀|哦|哈|啦|呢|掉)+$")
EXPLICIT_DESKTOP_STOP = re.compile(
    r"^(?:"
    r"(?:停止|取消|终止|中止|停掉|停下|关掉|关闭|暂停|别再?|不要)"
    r"(?:当前|这个|那个|刚才|现在|正在执行的?|桌面|所有|全部){0,3}"
    r"(?:任务|操作|执行|动作|点击|运行|干活|桌面任务)"
    r"|"
    r"(?:把|将)"
    r"(?:当前|这个|那个|刚才|现在|正在执行的?|桌面|所有|全部){0,3}"
    r"(?:任务|操作|执行|动作|桌面任务)"
    r"(?:停止|取消|终止|中止|停掉|停下|停|关掉|关闭|暂停)"
    r")$"
)
SHORT_DESKTOP_STOP = {
    "停",
    "停下",
    "停一下",
    "停止",
    "取消",
    "算了",
    "不用了",
    "打住",
    "别动",
    "别再动",
    "不要动",
    "别点",
    "别再点",
    "不要点",
    "别做",
    "别再做",
    "别搞",
    "别再搞",
    "别继续",
    "别再继续",
    "不要继续",
    "停手",
    "先停",
    "先停下",
    "别操作",
}


def strip_stop_affixes(text: str) -> str:
    name = compact(text)
    if not name:
        return ""
    prev = None
    while name and name != prev:
        prev = name
        name = STOP_LEAD.sub("", name)
        name = STOP_TAIL.sub("", name)
    return name


def is_explicit_desktop_stop(text: str) -> bool:
    """True for unambiguous desktop-stop commands even with spoken fillers (e.g. '呃，先停止操作吧')."""
    core = strip_stop_affixes(text)
    if not core:
        return False
    return bool(EXPLICIT_DESKTOP_STOP.fullmatch(core))


def is_desktop_stop(text: str, *, active: bool) -> bool:
    """Matches natural spoken stop requests while avoiding speech-only pauses ('别说话') and negated launches."""
    if is_explicit_desktop_stop(text):
        return True
    if not active:
        return False
    raw = compact(text)
    if raw in SHORT_DESKTOP_STOP:
        return True
    core = strip_stop_affixes(text)
    return core in SHORT_DESKTOP_STOP
FILLER = re.compile(r"[啊嗯唔欸呃额噢哦哎诶唉]+|那个那个|这个这个")
ACK = {
    "对",
    "对对",
    "对对对",
    "是的",
    "好的",
    "好",
    "明白",
    "知道了",
    "嗯对",
    "嗯好",
    "我知道了",
    "对啊",
    "嗯嗯好的",
    "我在听",
    "你接着说吧",
}
GO_ON = {"继续", "你继续", "请继续", "接着说", "你接着说"}
# Explicitly open phrases override even a confident endpoint. Do not use ASR punctuation alone.
OPEN = (
    "关于",
    "因为",
    "所以我",
    "如果",
    "假如",
    "然后",
    "但是",
    "比如",
    "或者",
    "还有",
    "接下来我",
    "我想说的是",
    "我想问的是",
    "帮我",
    "能不能帮我",
    "我想问一下",
    "我想",
    "我觉得",
    "我的意思是",
    "我是说",
    "我刚才说的是",
    "我是想说",
    "准确地说",
    "我想要一个",
    "帮我找一个",
    "能告诉我",
    "我先想想",
    "等我想想",
    "怎么说呢",
)
TRAILING = re.compile(
    r"(?:讲|写|给|做|要|找|说|听|看|买|订|挑|选|租|换)一(?:个|段|篇|首|件|张|本|份|条|位|辆|家|台)?$"
)


def compact(text):
    return re.sub(r"[^\w]", "", text).lower()


def switches_topic(text):
    """A replacement request with its own subject gets a fresh backend context."""
    return bool(
        re.match(
            r"^(?:好了|好吧|我们|那)?(?:换(?:一)?个话题|换个问题|聊点别的|别讲了换个话题).+",
            compact(text),
        )
    )


# A final ASR period can appear between a command and its missing argument.
# Anchor bare verbs to request prefixes so descriptions like “窗口已经打开” pass.
MISSING_TARGET = re.compile(
    r"^(?:ohmydive|skydive)?(?:请|麻烦你|帮我|给我|替我|我想|我想要|能不能|可以|先|再|然后|"
    r"执行任务|桌面任务|操作电脑|引导我|指导我|教我怎么|不对)*"
    r"(?:在.{1,24}(?:里|中)?)?"
    r"(?:打开|启动|切换到|点击|单击|双击|输入|按下|选中|查找|搜索|查一下|"
    r"改成|改为|换成|帮我执行|执行任务|引导我|指导我|教我怎么)"
    r"(?:一下|一个|这个里面的)?$"
)
MISSING_DESTINATION = re.compile(
    r"(?:把|将).{1,48}(?:移动到|移到|复制到|粘贴到|保存到|另存为|发给|改成|改为|重命名为)$"
)


def unfinished(text):
    name = compact(text)
    return (
        bool(MISSING_TARGET.fullmatch(name))
        or bool(MISSING_DESTINATION.search(name))
        or name.endswith(OPEN)
        or bool(TRAILING.search(name))
        or text.rstrip().endswith(("…", "...", "，", ","))
    )


def is_echo(name, spoken):
    # Only compare against recent locally generated lines, never the whole chat.
    return len(name) >= 5 and name in compact(spoken)


def reaction(name, overlap, interrupt_p):
    if FILLER.fullmatch(name):
        return True
    if not overlap:
        return False
    if name in ACK or name in GO_ON:
        return True
    return (
        interrupt_p is not None
        and interrupt_p < 0.3
        and name
        in {"是", "行", "行啊", "好啊", "没错", "确实", "是这样", "有道理", "我懂了"}
    )


# High-risk / irreversible intents must never enter speculative pre-dispatch and
# always require full high-confidence endpoint completion (done_p >= quick_p).
HIGH_RISK = re.compile(
    r"(?:发微信|发消息|发邮件|发给|发送|群发|回复.{0,12}(?:消息|微信|邮件|企微|飞书|钉钉)|"
    r"删除|删掉|移除|清空|卸载|格式化|粉碎|关机|重启电脑|"
    r"付款|支付|转账|汇款|下单|购买|结账|买单|确认付款|提交订单|提交表单|发布|推送|"
    r"rm\s+-[a-z]*rf|\b(?:delete|remove|send|pay|purchase|transfer|submit|publish|deploy|shutdown|reboot)\b)",
    re.I,
)
WEAK_TRAILING = re.compile(
    r"(?:的|把|将|给|在|从|到|和|跟|与|或|或者|还有|并且|而且|以及|顺便|然后|但是|因为|如果|那个|这个|"
    r"会|能|可以|要|想|应该|怎么|为什么|是否|能不能|要不要|"
    r"一下|一个|一条|一份|一张|一本|、|，|,|；|;|：|:|\.\.\.|…)$"
)


def is_high_risk(text: str) -> bool:
    return bool(HIGH_RISK.search(text or ""))


@dataclass(frozen=True)
class SpeculativeDecision:
    allow: bool
    tier: str
    reason: str


def evaluate_speculative(
    text: str,
    *,
    voiced: int,
    overlap: bool,
    spoken: str,
    stable_ms: float,
    since_last_ms: float,
    attempts: int,
    done_p: float | None = None,
    is_desktop: bool = False,
    tail_ready: bool = False,
    high_risk_latched: bool = False,
) -> SpeculativeDecision:
    """Pure local (<5ms) gate for single-turn speculative pre-dispatch (Option A)."""
    if high_risk_latched or is_high_risk(text):
        return SpeculativeDecision(False, "high_risk", "命中高危动作，禁用抢跑")
    tier = "desktop" if is_desktop else "readonly"
    name = compact(text)
    if not name or len(name) < TIMING.speculative_min_chars:
        return SpeculativeDecision(False, tier, "有效字符不足")
    if voiced < 4:
        return SpeculativeDecision(False, tier, "声音过短")
    if name in STOP:
        return SpeculativeDecision(False, tier, "暂停指令不抢跑")
    if reaction(name, overlap, None):
        return SpeculativeDecision(False, tier, "附和或语气词不抢跑")
    if is_echo(name, spoken):
        return SpeculativeDecision(False, tier, "疑似回声不抢跑")
    if unfinished(text) or WEAK_TRAILING.search(text.rstrip()):
        return SpeculativeDecision(False, tier, "语义尚未完整")
    if attempts >= TIMING.speculative_max_per_turn:
        return SpeculativeDecision(False, tier, "已达单轮抢跑次数上限")
    if attempts > 0 and since_last_ms < TIMING.speculative_cooldown_ms:
        return SpeculativeDecision(False, tier, "抢跑冷却中")
    if not tail_ready and stable_ms < TIMING.speculative_stable_ms:
        return SpeculativeDecision(False, tier, "等待文字稳定窗口")
    if done_p is not None:
        min_p = TIMING.speculative_done_p if tail_ready else TIMING.low_p
        if done_p < min_p:
            return SpeculativeDecision(False, tier, "语调完成度不足")
    return SpeculativeDecision(True, tier, "语义完整且稳定，允许后台抢跑")


@dataclass(frozen=True)
class Decision:
    action: str
    reason: str
    retry_at: int | None = None


def decide(
    text, *, voiced, overlap, spoken, done_p, interrupt_p, first_p=None, high_risk=False
):
    name = compact(text)
    if not name:
        return Decision("ignore", "没有识别到有效文字")
    if name in STOP:
        return Decision("stop", "听到暂停指令")
    if voiced < 4:
        return Decision("ignore", "声音过短")
    if reaction(name, overlap, interrupt_p):
        return Decision(
            "ignore", "短附和，继续原回复" if overlap else "语气词，不单独提问"
        )
    if is_echo(name, spoken):
        return Decision("ignore", "疑似播放回声")
    if unfinished(text):
        return Decision("hold", "语句还没说完")
    strict_high_risk = bool(high_risk or is_high_risk(text))
    if first_p is None:
        if done_p >= TIMING.quick_p:
            return Decision("answer", "说完概率高")
        if done_p < TIMING.low_p:
            return Decision("hold", "说完概率低")
        retry = TIMING.medium if done_p >= TIMING.medium_p else TIMING.uncertain
        return Decision("review", "稍等后复判", retry)
    # Silence raises endpoint scores even for unfinished audio. Never promote by timer alone.
    threshold = (
        TIMING.quick_p
        if strict_high_risk
        else (TIMING.medium_p if first_p >= TIMING.medium_p else TIMING.quick_p)
    )
    if done_p >= threshold:
        return Decision("answer", "复判确认说完")
    return Decision("hold", "复判仍不确定")


def takeover(text, interrupt_p, spoken):
    """High confidence early yield. A weak or ambiguous preview only lowers volume."""
    name = compact(text)
    if name in STOP:
        return True
    return (
        len(name) >= 3
        and not reaction(name, True, interrupt_p)
        and not is_echo(name, spoken)
        and interrupt_p is not None
        and interrupt_p >= TIMING.take_p
    )
