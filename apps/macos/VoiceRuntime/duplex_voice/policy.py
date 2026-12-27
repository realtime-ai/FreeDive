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


@dataclass(frozen=True)
class Decision:
    action: str
    reason: str
    retry_at: int | None = None


def decide(text, *, voiced, overlap, spoken, done_p, interrupt_p, first_p=None):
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
    if first_p is None:
        if done_p >= TIMING.quick_p:
            return Decision("answer", "说完概率高")
        if done_p < TIMING.low_p:
            return Decision("hold", "说完概率低")
        retry = TIMING.medium if done_p >= TIMING.medium_p else TIMING.uncertain
        return Decision("review", "稍等后复判", retry)
    # Silence raises endpoint scores even for unfinished audio. Never promote by timer alone.
    threshold = TIMING.medium_p if first_p >= TIMING.medium_p else TIMING.quick_p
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
