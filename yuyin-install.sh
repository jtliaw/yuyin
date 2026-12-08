#!/usr/bin/env bash
# 一键安装「语音」：所有文件都放在主文件夹里的「语音」文件夹（可见，包括虚拟环境 venv）
set -e
APP="$HOME/语音"

# 卸载：bash yuyin-install.sh uninstall
if [ "$1" = "uninstall" ]; then
  D="$(xdg-user-dir DESKTOP 2>/dev/null || echo "$HOME/Desktop")"
  rm -rf "$APP"
  rm -f "$HOME/.local/share/applications/yuyin.desktop" "$D/yuyin.desktop"
  echo "✅ 已彻底卸载「语音」（程序、虚拟环境、图标都已删除）。"
  exit 0
fi

echo "== 1/5 安装系统组件（需要输入开机密码）=="
sudo apt install -y python3-venv python3-tk xclip xdotool libportaudio2

echo "== 2/5 清理旧版 =="
DESK="$(xdg-user-dir DESKTOP 2>/dev/null || echo "$HOME/Desktop")"
rm -rf "$HOME/.local/share/shuohua"
rm -f "$HOME/.local/share/applications/shuohua.desktop" "$DESK/shuohua.desktop"

echo "== 3/5 写入程序文件 =="
mkdir -p "$APP"
cat > "$APP/yuyin.py" << 'PYEOF'
#!/usr/bin/env python3
# 语音：本地(离线) / 云端 / 自动 三种识别方式；本地模式边说边分段识别，说完更快出字
import threading, subprocess, time, json, os, io, wave, base64, re, sys
import fcntl, tempfile

# ---- 只允许开一个：已经在运行就把它的窗口调到最前面，本次直接退出 ----
_lock_fh = open(os.path.join(tempfile.gettempdir(), f"yuyin-{os.getuid()}.lock"), "w")
try:
    fcntl.flock(_lock_fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError:
    try:
        _ids = subprocess.run(["xdotool", "search", "--name", "^(语音|Voice)$"],
                              capture_output=True, text=True).stdout.split()
        if _ids:
            subprocess.run(["xdotool", "windowactivate", _ids[0]])
    except Exception:
        pass
    sys.exit(0)
import fcntl

# ---------- 只允许开一个：已经在运行就不再开第二个，只把已有的窗口提到最前面 ----------
LOCK_PATH = os.path.join(os.path.expanduser("~"), ".cache", "yuyin.lock")


def single_instance():
    try:
        os.makedirs(os.path.dirname(LOCK_PATH), exist_ok=True)
        fh = open(LOCK_PATH, "w")
    except Exception:
        return None                      # 拿不到锁文件就不限制，别影响正常使用
    try:
        fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:                      # 锁已经被另一个「语音」占着
        try:
            subprocess.run(["xdotool", "search", "--name", "^(语音|Voice)$", "windowactivate"],
                           timeout=3, capture_output=True)
        except Exception:
            pass
        sys.exit(0)
    return fh


_LOCK_HANDLE = single_instance()        # 要一直拿着这个引用，程序退出时系统自动释放
import tkinter as tk
from PIL import Image, ImageTk
import urllib.request, urllib.error
import numpy as np
import sounddevice as sd
import customtkinter as ctk
from faster_whisper import WhisperModel

SR = 16000
LIVE_MODEL = "tiny"             # 灰色实时预览用的小模型
ALPHA = 0.92                    # 窗口透明度，越小越透明
OUTPUT_CHINESE = "simplified"   # "simplified" 简体 / "traditional" 繁體

# 云端识别：可选 Gemini（谷歌）或 Groq。模型名以后如果停用了，改这里即可
GEMINI_URL = "https://generativelanguage.googleapis.com/v1beta/models"
GEMINI_FIRST = ("gemini-flash-lite-latest", "gemini-flash-latest")   # 永远指向最新版的别名（和屏幕翻译软件一样）
_THINK_OK = {}
GROQ_URL = "https://api.groq.com/openai/v1/audio/transcriptions"
GROQ_LIST_URL = "https://api.groq.com/openai/v1/models"
# 模型名会自动查找并记住；Gemini 留空表示「第一次使用时自动选最新的 flash 模型」
MODELS = {"gemini": "", "groq": "whisper-large-v3"}
PROVIDERS = {"gemini": "Gemini", "groq": "Groq"}
SITES = {"gemini": "到 aistudio.google.com 用谷歌账号免费创建密钥",
         "groq": "到 console.groq.com 免费注册后创建密钥"}

LEVELS = {"快": ("base", 1), "标准": ("small", 5), "高": ("medium", 5)}
MODE_NAMES = {"local": "本地", "auto": "自动", "cloud": "云端"}
TR = {
    "语音": "Voice", "⚙ 设置": "⚙ Settings", "正在加载模型…": "Loading models…", "加载中…": "Loading…",
    "识别完自动粘贴到刚才的窗口": "Auto-paste into the previous window", "🗑 清除": "🗑 Clear",
    "🎤 点击说话": "🎤 Tap to speak", "⏹ 说完了，点这里": "⏹ Done - tap here",
    "准备好了（{m}模式·{l}），点绿色按钮说话。": "Ready ({m} mode · {l}). Tap the green button to speak.",
    "🔴 正在听…灰字是预览，说完一句会自动修正。": "🔴 Listening… grey text is a preview; each sentence is corrected when you pause.",
    "🔴 正在听…说完一句会自动识别，说完请再点一下。": "🔴 Listening… each sentence is recognised when you pause. Tap again when finished.",
    "🔴 正在听…说完请再点一下（云端识别）。": "🔴 Listening… tap again when finished (cloud recognition).",
    "云端模式要先点「⚙ 设置」填写密钥。": "Cloud mode needs an API key. Open ⚙ Settings to add one.",
    "识别中…": "Recognising…", "正在识别…": "Recognising…",
    "云端都失败，已改用本地：": "All cloud services failed, used local instead: ",
    "云端不可用，改用本地识别…": "Cloud unavailable - switching to local recognition…",
    "识别失败：": "Recognition failed: ",
    "🗑 已清空，可以重新说话。": "🗑 Cleared. You can speak again.",
    "🗑 已删除刚才粘贴的文字，可以重新说话。": "🗑 Removed the text just pasted. You can speak again.",
    "没听清，请再点一次说话。": "Couldn't hear that - please try again.",
    "✅ 已复制，按 Ctrl+V 可粘贴。": "✅ Copied. Press Ctrl+V to paste.",
    "✅ 已粘贴到刚才的窗口，也已复制。": "✅ Pasted into the previous window and copied.",
    "正在重启以切换界面语言…": "Restarting to change the interface language…",
    "切换中…": "Switching…",
    "正在加载本地模型…第一次用要下载，请稍等。": "Loading the local model… the first use needs a download, please wait.",
    "已保存（{m}模式）。": "Saved ({m} mode).",
    "还没填密钥，暂按本地运行。": " No API key yet, running locally for now.",
    "设置窗口出错：": "Settings window error: ",
    "正在重启以改变窗口大小…": "Restarting to change the window size…",
    "窗口大小": "Window size", "小": "Small", "中": "Medium", "大": "Large",
    "点击说话": "Tap to speak", "说完了": "Done",
    "自定义替换（每行一条：识别错的 = 正确的）": "Custom replacements (one per line: misheard = correct)",
    "例如：": "e.g.",
    "设置": "Settings", "保存": "Save", "说话语言": "Speech language",
    "华语": "Mandarin", "马来文": "Malay", "英文": "English", "华+马": "Mandarin+Malay",
    "华+英": "Mandarin+English", "三语": "All three",
    "只听华语（普通话）。": "Mandarin only.",
    "只听马来文，已内置地址词库。本地小模型的马来文数字容易写错，建议用云端或「高」精度。":
        "Malay only, with a built-in Malaysian address word list. Small local models often get Malay numbers wrong - prefer cloud or High precision.",
    "只听英文。": "English only.",
    "华语和马来文二选一，不含英文；夹杂时建议用 Gemini 云端。":
        "Mandarin or Malay (no English). For mixed sentences, use Gemini cloud.",
    "华语和英文二选一，也可夹杂在同一句里；夹杂时建议用 Gemini 云端。":
        "Mandarin or English, mixing allowed inside a sentence. For mixing, use Gemini cloud.",
    "华语、马来文、英文三种，可以夹杂在同一句里。夹杂最吃力，建议用 Gemini 云端。":
        "Mandarin, Malay and English, mixing allowed inside a sentence. The hardest case - use Gemini cloud.",
    "马来文/自动：华语数字写成阿拉伯数字": "Malay modes: write spoken numbers as digits",
    "（例如「十二号」→ 12号，「五零四五零」→ 50450）":
        "(e.g. 十二号 → 12号, 五零四五零 → 50450, dua belas → 12)",
    "识别方式": "Recognition method", "本地": "Local", "自动": "Auto", "云端": "Cloud",
    "完全离线，免费不限量，声音不上传，速度取决于你的电脑。":
        "Fully offline, free and unlimited. Audio never leaves your computer. Speed depends on your PC.",
    "先用首选云端，失败换另一个云端，都失败才用本地。至少填一个密钥。":
        "Tries your preferred cloud service first, then the other, and uses local only if both fail. At least one API key is needed.",
    "只用云端（首选失败会换另一个），必须联网，声音会上传给服务商。":
        "Cloud only (the other service is tried if the first fails). Needs internet; your audio is sent to the provider.",
    "先试哪个云端服务（失败会自动试另一个）": "Which cloud service to try first (the other is the fallback)",
    "{name} 密钥": "{name} API key",
    "到 aistudio.google.com 用谷歌账号免费创建密钥": "Create a free key at aistudio.google.com with a Google account",
    "到 console.groq.com 免费注册后创建密钥": "Sign up free at console.groq.com, then create a key",
    "显示密钥（核对粘贴对不对）": "Show keys (to check what you pasted)",
    "本地识别精度（越高越准，越慢）": "Local precision (higher = more accurate, slower)",
    "快": "Fast", "标准": "Standard", "高": "High",
    "base 模型：最快，准确度一般。": "base model: fastest, average accuracy.",
    "small 模型：更准，慢约 3 倍（第一次要下载约 460MB）。": "small model: more accurate, about 3x slower (first use downloads ~460 MB).",
    "medium 模型：最准也最慢（第一次要下载约 1.5GB）。": "medium model: most accurate and slowest (first use downloads ~1.5 GB).",
    "本地模式显示灰色实时预览": "Show grey live preview (local mode)",
    "地名和常用词自动纠正": "Auto-correct place names and custom words",
    "（例如 jhoho balu → Johor Bahru，getai → kedai）": "(e.g. jhoho balu → Johor Bahru, getai → kedai)",
    "常用词（路名、店名等，逗号隔开；识别错了会按发音自动纠正）": "Custom words (street/shop names etc., comma-separated; misheard words are auto-corrected by sound)",
    "密钥不对或被拒绝": "Invalid key or access denied",
    "被拒绝（密钥不对或地区不支持）": "Denied (invalid key or region not supported)",
    "额度用完或请求太频繁": "Quota used up or too many requests",
    "请求被拒绝": "Request rejected", "找不到模型": "Model not found",
    "服务器错误 {code}": "Server error {code}", "没有网络": "No network",
    "没有可用的密钥": "No usable API key",
    "找不到可用的 Gemini 模型": "No usable Gemini model found",
    "找不到可用的 Groq 语音模型": "No usable Groq speech model found",
    "{p}失败：{r}": "{p} failed: {r}",
    "：": ": ", "，": ", ", "；": "; ",
}
UI = UI_SAVED = "zh"      # 界面语言：zh 中文 / en English


def tr(s):
    return TR.get(s, s) if UI == "en" else s


CONF = os.path.join(os.path.dirname(os.path.abspath(__file__)), "settings.json")

try:
    from opencc import OpenCC
    _t2s = OpenCC("t2s" if OUTPUT_CHINESE == "simplified" else "s2t").convert
except Exception:
    _t2s = lambda s: s

# 马来西亚地址常用词（马来文模式会自动提示给识别模型，提高地名准确度）
MALAY_WORDS = ("Jalan, Lorong, Persiaran, Lebuh, Lebuhraya, Taman, Bandar, Kampung, Seksyen, "
               "Bukit, Kuala Lumpur, Petaling Jaya, Shah Alam, Subang Jaya, Klang, Johor Bahru, "
               "Pulau Pinang, George Town, Ipoh, Melaka, Seremban, Kuching, Kota Kinabalu, "
               "Selangor, Wilayah Persekutuan, Negeri Sembilan, Perak, Kedah, Pahang, "
               "Terengganu, Kelantan, Sarawak, Sabah.")
LANG_NAMES = {"zh": "华语", "ms": "马来文", "en": "英文", "auto": "华+马", "zhen": "华+英", "mix": "三语"}
SIZES = {"小": 0.32, "中": 0.4, "大": 0.5}      # 窗口大小（木框图片的缩放比例）
CANDS = {"auto": ("zh", "ms"), "zhen": ("zh", "en"), "mix": ("zh", "ms", "en")}   # 夹杂模式下，每一段在这几种里选
MIX_SAMPLE = "我明天要去 Jalan Bunga Raya 的 office，nombor 12，然后下午 3 点有 meeting。Boleh tolong hantar location tu?"
_CN_DIGITS = {"零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
              "五": 5, "六": 6, "七": 7, "八": 8, "九": 9}
_CN_RUN = re.compile(r"[零〇一二三四五六七八九十百千万两]+")


def cn2int(run):
    total = section = num = 0
    for ch in run:
        if ch in _CN_DIGITS:
            num = _CN_DIGITS[ch]
        elif ch in "十百千":
            section += (num or 1) * {"十": 10, "百": 100, "千": 1000}[ch]
            num = 0
        elif ch == "万":
            section += num
            total += (section or 1) * 10000
            section = num = 0
    return total + section + num


def cn_numbers_to_digits(text):
    """把华语说出的数字写成阿拉伯数字：十二号→12号，五零四五零→50450"""
    def f(m):
        run = m.group(0)
        nxt = text[m.end():m.end() + 1]
        unit_next = bool(nxt) and nxt in "号楼座栋室"
        if any(c in run for c in "十百千万"):
            return str(cn2int(run)) if (len(run) >= 2 or unit_next) else run
        if len(run) >= 2:
            return "".join(str(_CN_DIGITS[c]) for c in run)
        return str(_CN_DIGITS[run]) if unit_next else run
    return _CN_RUN.sub(f, text)


_MS_DIG = {"kosong": 0, "satu": 1, "dua": 2, "tiga": 3, "empat": 4, "lima": 5,
           "enam": 6, "tujuh": 7, "lapan": 8, "sembilan": 9}
_MS_POS = {"sepuluh", "sebelas", "seratus", "seribu", "belas", "puluh", "ratus", "ribu"}
_MS_TOK = "|".join(sorted(list(_MS_DIG) + list(_MS_POS), key=len, reverse=True))
_MS_RUN = re.compile(rf"\b(?:{_MS_TOK})(?:\s+(?:{_MS_TOK}))*\b", re.I)
_MS_CTX = re.compile(r"(?:\bno\.?|nombor|\blot|\bunit|\bblok|\btingkat|\blevel|\bjalan|\blorong|"
                     r"\bseksyen|\bfasa|\bpresint)\s*$", re.I)


def ms2int(tokens):
    total = section = cur = 0
    for t in tokens:
        if t in _MS_DIG:
            cur = _MS_DIG[t]
        elif t == "sepuluh":
            section += 10
        elif t == "sebelas":
            section += 11
        elif t == "seratus":
            section += 100
        elif t == "seribu":
            total += 1000
        elif t == "belas":
            section += 10 + cur
            cur = 0
        elif t == "puluh":
            section += (cur or 1) * 10
            cur = 0
        elif t == "ratus":
            section += (cur or 1) * 100
            cur = 0
        elif t == "ribu":
            total += ((section + cur) or 1) * 1000
            section = cur = 0
    return total + section + cur


_MS_WORDS = list(_MS_DIG) + sorted(_MS_POS)


def _lev(a, b):
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        cur = [i]
        for j, cb in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (ca != cb)))
        prev = cur
    return prev[-1]


def fuzzy_number_words(tok):
    """小模型常把「enam belas」连写成乱码（如 anambalaz）。把长乱码拆回最像的数字词，拆不开返回 None"""
    t = tok.lower()
    n = len(t)
    INF = 99
    best = [(INF, [])] * (n + 1)
    best[0] = (0, [])
    for i in range(1, n + 1):
        for j in range(max(0, i - 9), i):
            if best[j][0] >= INF or i - j < 3:
                continue
            piece = t[j:i]
            for w in _MS_WORDS:
                if abs(len(piece) - len(w)) > 2:
                    continue
                d = _lev(piece, w)
                if d <= (1 if len(w) <= 4 else 2):
                    c = best[j][0] + d
                    if c < best[i][0]:
                        best[i] = (c, best[j][1] + [w])
    cost, words = best[n]
    if cost < INF and len(words) >= 2 and cost <= 0.5 * n and any(w in _MS_POS for w in words):
        return words
    return None


def ms_numbers_to_digits(text):
    """把马来文数字词写成阿拉伯数字：dua belas→12，lima kosong empat lima kosong→50450"""
    def fz(m):
        words = fuzzy_number_words(m.group(1))
        if not words:
            return m.group(0)
        tail = m.group(2) or ""
        if tail:     # 模型有时会在乱码后多吐一个数字（如 ampapurulapur.8），和数字词的末位相同就去掉
            val = str(ms2int(words)) if any(w in _MS_POS for w in words) else \
                "".join(str(_MS_DIG[w]) for w in words)
            if tail[-1] == val[-1]:
                tail = ""
        return " ".join(words) + tail
    text = re.sub(r"([A-Za-z]{8,})([.,]?\d)?", fz, text)

    def f(m):
        toks = m.group(0).lower().split()
        if len(toks) == 1 and not _MS_CTX.search(text[:m.start()]):
            return m.group(0)          # 单个词（如 satu）只有在 No./nombor 之后才转换
        if any(t in _MS_POS for t in toks):
            return str(ms2int(toks))
        return "".join(str(_MS_DIG[t]) for t in toks)
    return _MS_RUN.sub(f, text)


PLACES = [
    "Johor Bahru", "Kuala Lumpur", "Petaling Jaya", "Shah Alam", "Subang Jaya", "George Town",
    "Kota Kinabalu", "Kota Bharu", "Kuala Terengganu", "Alor Setar", "Sungai Petani", "Port Dickson",
    "Batu Pahat", "Iskandar Puteri", "Pasir Gudang", "Kota Tinggi", "Cameron Highlands",
    "Genting Highlands", "Teluk Intan", "Seri Iskandar", "Alor Gajah", "Bukit Mertajam",
    "Bayan Lepas", "Batu Kawan", "Balik Pulau", "Lahad Datu", "Sri Aman", "Kuala Selangor",
    "Sungai Buloh", "Wangsa Maju", "Mont Kiara", "Bukit Jalil", "Sri Petaling", "Seri Kembangan",
    "Batu Caves", "Bukit Bintang", "Taman Tun Dr Ismail", "Taman Desa", "Bandar Utama",
    "Bandar Sunway", "Bandar Baru Bangi", "Bandar Puteri Puchong", "Kota Damansara",
    "Mutiara Damansara", "Desa ParkCity", "Sri Hartamas", "Taman Melawati", "Taman Connaught",
    "Bandar Tun Razak", "Kampung Baru", "Pandan Indah", "Kota Kemuning", "Setia Alam", "Putra Heights",
    "Johor", "Kedah", "Kelantan", "Melaka", "Negeri Sembilan", "Pahang", "Perak", "Perlis",
    "Pulau Pinang", "Penang", "Sabah", "Sarawak", "Selangor", "Terengganu", "Putrajaya", "Labuan",
    "Wilayah Persekutuan", "Kulai", "Skudai", "Muar", "Segamat", "Kluang", "Pontian", "Mersing",
    "Kulim", "Langkawi", "Kuantan", "Temerloh", "Bentong", "Ipoh", "Taiping", "Lumut", "Manjung",
    "Kampar", "Jasin", "Seremban", "Nilai", "Rembau", "Butterworth", "Kangar", "Kuching", "Sibu",
    "Miri", "Bintulu", "Sarikei", "Sandakan", "Tawau", "Keningau", "Klang", "Kajang", "Bangi",
    "Puchong", "Cyberjaya", "Rawang", "Sepang", "Banting", "Ampang", "Cheras", "Kepong", "Sentul",
    "Setapak", "Bangsar", "Damansara", "Serdang", "Balakong", "Semenyih", "Gombak", "Segambut",
    "Titiwangsa", "Brickfields"]
_PLACE_KEYS = None


def _pkey(s):
    """按马来语发音简化拼写：Johor Bahru 和 jhoho balu 都变成同一个 jobaru"""
    s = re.sub(r"[^a-z]", "", s.lower())
    s = re.sub(r"(?<![csgnk])h", "", s)                # h 不跟在 c/s/g/n/k 后面就不发音
    s = s.replace("l", "r")                            # l/r 常混
    s = re.sub(r"(?<=[aeiou])r(?![aeiou])", "", s)     # 元音后、辅音前/词尾的 r 常不发音
    return re.sub(r"(.)\1+", r"\1", s)               # 叠字合并


def fix_places(text):
    """把识别得不准的马来西亚地名纠正回正确写法：jhoho balu → Johor Bahru"""
    global _PLACE_KEYS
    if _PLACE_KEYS is None:
        _PLACE_KEYS = [(p, _pkey(p), len(p.split())) for p in PLACES]
    extra = [w.strip() for w in re.split(r"[,，;；]", HINT_WORDS or "") if re.search(r"[A-Za-z]{4}", w)]
    keys = _PLACE_KEYS + [(p, _pkey(p), len(p.split())) for p in extra]
    toks = [(m.start(), m.end()) for m in re.finditer(r"[A-Za-z][A-Za-z'’-]*", text)]
    out, last, i = [], 0, 0
    while i < len(toks):
        best = None                                    # (相似度, 窗口词数, 地名)
        for n in range(1, 5):
            j = i + n
            if j > len(toks):
                break
            if any(text[toks[k][1]:toks[k + 1][0]].strip() for k in range(i, j - 1)):
                break                                  # 中间隔着标点就不连起来看
            wk = _pkey(text[toks[i][0]:toks[j - 1][1]])
            if len(wk) < 5:
                continue
            for p, pk, pn in keys:
                if abs(pn - n) > 1 or abs(len(pk) - len(wk)) > 2:
                    continue
                sim = 1 - _lev(wk, pk) / max(len(wk), len(pk))
                if sim >= 0.85 and (best is None or (sim, n) > best[:2]):
                    best = (sim, n, p)
        if best:
            end = toks[i + best[1] - 1][1]
            out.append(text[last:toks[i][0]] + best[2])
            last = end
            i += best[1]
        else:
            i += 1
    return "".join(out) + text[last:]


COMMON_WORDS = ["kedai", "runcit", "perabot", "elektrik", "farmasi", "bengkel", "pasaraya", "stesen",
                "sekolah", "masjid", "pejabat", "bangunan", "kompleks", "kopitiam", "makanan",
                "minuman", "pakaian", "motosikal", "kereta", "tayar"]


def _lkey(s):
    """更宽松的发音简化：浊音/清音（b-p d-t g-k）、相近元音（e-i o-u）都合并，Kedai 和 getai 变成同一个"""
    s = re.sub(r"[^a-z]", "", s.lower())
    s = re.sub(r"(?<![csgnk])h", "", s)
    s = s.translate(str.maketrans("bdgcvfzeoq", "ptkkppsiuk"))
    return re.sub(r"(.)\1+", r"\1", s)


def fix_words(text):
    """按发音纠正：你填的「常用词」（路名、店名）优先；马来文模式再加上一小批常见店铺用词"""
    user = [w.strip() for w in re.split(r"[,，;；]", HINT_WORDS or "") if re.search(r"[A-Za-z]{4}", w)]
    common = COMMON_WORDS if LANG in ("ms", "auto") else []
    cands = [(w, _lkey(w), len(w.split()), 0.78 if len(_lkey(w)) < 12 else 0.7, 0.05) for w in user] + \
            [(w, _lkey(w), 1, 0.9, 0.0) for w in common]
    if not cands:
        return text
    toks = [(m.start(), m.end()) for m in re.finditer(r"[A-Za-z][A-Za-z'’-]*", text)]
    out, last, i = [], 0, 0
    while i < len(toks):
        best = None                                    # (得分, 窗口词数, 正确写法或 None=保持原样)
        for n in range(1, 4):
            j = i + n
            if j > len(toks):
                break
            if any(text[toks[k][1]:toks[k + 1][0]].strip() for k in range(i, j - 1)):
                break
            raw = text[toks[i][0]:toks[j - 1][1]]
            wk = _lkey(raw)
            if len(wk) < 5:
                continue
            for w, k2, wn, thr, bonus in cands:
                if abs(wn - n) > 1 or abs(len(k2) - len(wk)) > 2:
                    continue
                if raw.lower() == w.lower():
                    cand = (3.0, n, None)              # 已经是对的
                else:
                    sim = 1 - _lev(wk, k2) / max(len(wk), len(k2))
                    if sim < thr:
                        continue
                    new = w if bonus else (w[0].upper() + w[1:] if raw[0].isupper() else w)
                    cand = (sim + bonus, n, new)
                if best is None or cand[:2] > best[:2]:
                    best = cand
        if best:
            if best[2] is not None:
                out.append(text[last:toks[i][0]] + best[2])
                last = toks[i + best[1] - 1][1]
            i += best[1]
        else:
            i += 1
    return "".join(out) + text[last:]


def parse_rules(text):
    """每行一条：识别错的 = 正确的（也可以用 → 或 ->）；# 开头是注释"""
    rules = []
    for line in (text or "").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        m = re.split(r"\s*(?:=|＝|→|->)\s*", line, maxsplit=1)
        if len(m) == 2 and m[0].strip() and m[1].strip():
            rules.append((m[0].strip(), m[1].strip()))
    return rules


def _sub_rule(s, wrong, right):
    pat = re.escape(wrong)
    if re.match(r"[A-Za-z0-9]", wrong[:1]):
        pat = r"(?<![A-Za-z0-9])" + pat
    if re.match(r"[A-Za-z0-9]", wrong[-1:]):
        pat += r"(?![A-Za-z0-9])"
    return re.sub(pat, lambda m: right, s, flags=re.I)


def apply_rules(s):
    """固定写法：sendirian berhad → Sdn Bhd；nombor 12 → No. 12；再加上你自己写的替换规则"""
    s = re.sub(r"(?<![A-Za-z])sendirian\s+berhad(?![A-Za-z])", "Sdn Bhd", s, flags=re.I)
    s = re.sub(r"(?<![A-Za-z])sdn\.?\s*bhd\.?(?![A-Za-z])", "Sdn Bhd", s, flags=re.I)
    s = re.sub(r"(?<![A-Za-z])berhad(?![A-Za-z])", "Bhd", s, flags=re.I)
    words = "nombor|no" + ("" if LANG == "en" else "|number")
    s = re.sub(rf"(?<![A-Za-z])(?:{words})\.?\s*[:：]?\s*(?=\d)", "No. ", s, flags=re.I)
    for wrong, right in parse_rules(RULES):
        s = _sub_rule(s, wrong, right)
    return s


def conv(s):
    s = _t2s(s)
    if LANG in ("ms", "auto", "mix"):
        if DIGITS:
            s = ms_numbers_to_digits(cn_numbers_to_digits(s))
        if PLACES_FIX:
            s = fix_places(s)
    if PLACES_FIX:
        s = fix_words(s)
    return apply_rules(s)

# ---------- 设置（在软件里点「⚙ 设置」修改，会自动记住）----------
cur_level, MODE, LIVE_PREVIEW, HINT_WORDS = "标准", "local", True, ""
PROVIDER, KEYS = "gemini", {}
LANG, DIGITS, PLACES_FIX = "zh", True, True
SIZE_NAME = SIZE_SAVED = "中"
RULES = ""      # 自定义替换规则（多行文字）   # 说话语言：zh 华语 / ms 马来文 / auto 自动；DIGITS 华语数字转阿拉伯数字
try:
    with open(CONF, encoding="utf-8") as f:
        _c = json.load(f)
    if _c.get("level") in LEVELS:
        cur_level = _c["level"]
    if _c.get("mode") in MODE_NAMES:
        MODE = _c["mode"]
    LIVE_PREVIEW = bool(_c.get("preview", LIVE_PREVIEW))
    HINT_WORDS = str(_c.get("hint", ""))
    if _c.get("size") in SIZES:
        SIZE_NAME = SIZE_SAVED = _c["size"]
    if _c.get("ui") in ("zh", "en"):
        UI = UI_SAVED = _c["ui"]
    if _c.get("lang") in LANG_NAMES:
        LANG = _c["lang"]
    DIGITS = bool(_c.get("digits", DIGITS))
    PLACES_FIX = bool(_c.get("places", PLACES_FIX))
    RULES = str(_c.get("rules", ""))
    if _c.get("provider") in PROVIDERS:
        PROVIDER = _c["provider"]
    if isinstance(_c.get("models"), dict):
        for _k in MODELS:
            if _c["models"].get(_k):
                MODELS[_k] = str(_c["models"][_k])
    if not MODELS["gemini"].endswith("-latest"):      # 旧版自动选的具体型号（容易被挤爆），改回别名
        MODELS["gemini"] = ""
    if isinstance(_c.get("keys"), dict):
        KEYS = {str(k): str(v).strip() for k, v in _c["keys"].items()}
    elif _c.get("key"):
        KEYS = {"groq": str(_c["key"]).strip()}
except Exception:
    pass
FINAL_MODEL, BEAM_SIZE = LEVELS[cur_level]

live_model = final_model = None
loaded_final = None
frames = []
stream = None
recording = False
last_win = None
worker = None
cut = 0             # 已经分段识别完的位置
committed = []      # 已经识别好的句子
pasted_win = None
pasted_len = 0


# ---------- 声音处理小工具 ----------
BLK = 1600   # 0.1 秒
SILB = 7     # 连续 0.7 秒安静，算一次停顿


def block_rms(x):
    n = len(x) // BLK
    if n == 0:
        return np.zeros(0)
    return np.sqrt((x[:n * BLK].reshape(n, BLK) ** 2).mean(axis=1))


def has_speech(x):
    r = block_rms(x)
    return len(r) > 0 and int((r > 0.01).sum()) >= 3


def find_split(tail):
    """在一段录音里找「说完一句、停顿一下」的位置，找不到返回 None"""
    r = block_rms(tail)
    n = len(r)
    if n < 18:
        return None
    thr = max(0.01, float(np.percentile(r, 10)) * 3)
    voiced = r > thr
    best, cnt = None, 0
    for i in range(n - SILB):
        if voiced[i]:
            cnt += 1
            if cnt >= 10 and not voiced[i + 1:i + 1 + SILB].any():
                best = i + 3
    return None if best is None else best * BLK


def join_texts(parts):
    """把分段识别的句子接起来；拉丁字母/数字之间补一个空格（Jalan Bunga Raya + nombor 12）"""
    out = ""
    for p in parts:
        if not p:
            continue
        if out and out[-1].isascii() and p[0].isascii() and p[0].isalnum() \
                and (out[-1].isalnum() or out[-1] in ".,!?;:)"):
            out += " "
        out += p
    return out


def normalize(x):
    peak = float(np.abs(x).max()) if len(x) else 0.0
    return x * min(0.9 / peak, 8.0) if peak > 0 else x


def prompt_text(lang="zh", prefix=""):
    if LANG == "mix":
        return ("以下是马来西亚人的日常说话，华语、马来文（Bahasa Melayu）和英文（English）会夹杂在一起，"
                f"各种语言保持原样，例如：{MIX_SAMPLE} " + MALAY_WORDS + " " + (HINT_WORDS or "")
                + " " + prefix[-40:])
    if LANG == "zhen":
        return ("以下是华语和英文夹杂的日常说话（马来西亚华人常见），各种语言保持原样，"
                "例如：我明天下午 3 点有个 meeting，然后要 submit 那份 report。 "
                + (HINT_WORDS or "") + " " + prefix[-40:])
    if lang == "en":
        return "The following is spoken English, with proper punctuation. " + (HINT_WORDS or "") + " " + prefix[-60:]
    if lang == "ms":
        return ("Alamat di Malaysia: No. 12, Jalan Bunga Raya, Taman Desa, 58100 Kuala Lumpur, "
                "Wilayah Persekutuan. " + MALAY_WORDS + " Nombor: kosong, satu, dua, tiga, empat, lima, "
                "enam, tujuh, lapan, sembilan, sepuluh, sebelas, enam belas, dua puluh, "
                "empat puluh lapan, seratus, seribu. " + (HINT_WORDS or "") + " " + prefix[-60:])
    scr = "简体中文" if OUTPUT_CHINESE == "simplified" else "繁體中文"
    return f"以下是普通话的句子，使用{scr}和标点符号。" + (HINT_WORDS or "") + prefix[-40:]


def pick_lang(model, audio):
    """夹杂模式：先判断这一段主要是哪种语言（马来语常被识别成印尼语，一并算马来文）"""
    cands = CANDS.get(LANG)
    if not cands:
        return LANG
    try:
        probs = dict(model.detect_language(normalize(audio))[2])
        score = {"zh": probs.get("zh", 0.0) + probs.get("yue", 0.0),
                 "ms": probs.get("ms", 0.0) + probs.get("id", 0.0),
                 "en": probs.get("en", 0.0)}
        return max(cands, key=lambda c: score[c])
    except Exception:
        return cands[0]


def recognize_local(audio, prefix=""):
    lang = pick_lang(final_model, audio)
    segs, _ = final_model.transcribe(
        normalize(audio), language=lang, initial_prompt=prompt_text(lang, prefix),
        beam_size=BEAM_SIZE, best_of=5, temperature=[0.0, 0.2, 0.4],
        condition_on_previous_text=False, vad_filter=True,
        vad_parameters=dict(min_silence_duration_ms=500))
    return conv("".join(s.text for s in segs).strip())


def make_wav(x):
    pcm = (np.clip(x, -1, 1) * 32767).astype("<i2").tobytes()
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(pcm)
    return buf.getvalue()


def build_multipart(fields, wav_bytes):
    b = "----yuyin" + os.urandom(8).hex()
    body = b""
    for k, v in fields.items():
        body += (f'--{b}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n').encode("utf-8")
    body += (f'--{b}\r\nContent-Disposition: form-data; name="file"; filename="a.wav"\r\n'
             f'Content-Type: audio/wav\r\n\r\n').encode() + wav_bytes + f"\r\n--{b}--\r\n".encode()
    return body, "multipart/form-data; boundary=" + b


cloud_note = ""     # 最近一次云端识别的结果说明（用了哪家、谁失败了）


def api_key(p):
    return str(KEYS.get(p, "")).strip()


def have_any_key():
    return any(api_key(p) for p in PROVIDERS)


def save_conf():
    try:
        with open(CONF, "w", encoding="utf-8") as f:
            json.dump({"mode": MODE, "provider": PROVIDER, "keys": KEYS, "level": cur_level,
                       "preview": LIVE_PREVIEW, "hint": HINT_WORDS, "models": MODELS,
                       "lang": LANG, "digits": DIGITS, "ui": UI_SAVED, "places": PLACES_FIX, "rules": RULES, "size": SIZE_SAVED},
                      f, ensure_ascii=False)
        os.chmod(CONF, 0o600)
    except Exception:
        pass


def _get_json(url, headers):
    headers = dict(headers, **{"User-Agent": "yuyin/1.0"})
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=20) as r:
        return json.loads(r.read().decode("utf-8"))


def discover_gemini():
    """向谷歌询问现在有哪些模型：优先「永远最新」的别名，其次版本最高的正式版 flash"""
    data = _get_json(f"{GEMINI_URL}?pageSize=200", {"x-goog-api-key": api_key("gemini")})
    names = [str(m.get("name", "")).replace("models/", "") for m in data.get("models", [])
             if "generateContent" in m.get("supportedGenerationMethods", [])]
    for pref in GEMINI_FIRST:
        if pref in names:
            return pref
    stable = [n for n in names if re.fullmatch(r"gemini-\d+(\.\d+)?-flash", n)]
    if stable:
        return max(stable, key=lambda n: tuple(int(x) for x in re.findall(r"\d+", n)))
    raise RuntimeError(tr("找不到可用的 Gemini 模型"))


def discover_groq():
    data = _get_json(GROQ_LIST_URL, {"Authorization": "Bearer " + api_key("groq")})
    ids = [str(m.get("id", "")) for m in data.get("data", [])]
    ids = [i for i in ids if "whisper" in i and "distil" not in i]
    for want in ("whisper-large-v3", "whisper-large-v3-turbo"):
        if want in ids:
            return want
    if ids:
        return sorted(ids)[-1]
    raise RuntimeError(tr("找不到可用的 Groq 语音模型"))


def pick_model(p):
    name = discover_gemini() if p == "gemini" else discover_groq()
    MODELS[p] = name
    save_conf()
    return name


def _with_model_retry(p, call):
    """模型名没填或已停用（404）时，自动查找最新可用的模型再试一次"""
    model = MODELS.get(p) or pick_model(p)
    try:
        return call(model)
    except urllib.error.HTTPError as e:
        if e.code == 404:
            new = pick_model(p)
            if new != model:
                return call(new)
        raise


def recognize_groq(audio):
    wav = make_wav(normalize(audio))

    def call(model):
        fields = {"model": model, "temperature": "0", "response_format": "json",
                  "prompt": prompt_text(LANG if LANG in ("ms", "en") else "zh")}
        if LANG in ("zh", "ms", "en"):        # 夹杂模式不指定语言，让 Whisper 自己判断
            fields["language"] = LANG
        body, ctype = build_multipart(fields, wav)
        req = urllib.request.Request(GROQ_URL, data=body, headers={
            "Authorization": "Bearer " + api_key("groq"), "Content-Type": ctype,
            "User-Agent": "yuyin/1.0"})
        with urllib.request.urlopen(req, timeout=30) as r:
            data = json.loads(r.read().decode("utf-8"))
        return conv(str(data.get("text", "")).strip())
    return _with_model_retry("groq", call)


def _gemini_post(model, body):
    """调用一次 Gemini：关掉「思考」更快更不容易被挤爆；500/503 自动重试一次"""
    url = f"{GEMINI_URL}/{model}:generateContent"

    def once(b):
        req = urllib.request.Request(url, data=json.dumps(b).encode("utf-8"), headers={
            "x-goog-api-key": api_key("gemini"), "Content-Type": "application/json",
            "User-Agent": "yuyin/1.0"})
        with urllib.request.urlopen(req, timeout=40) as r:
            return json.loads(r.read().decode("utf-8"))
    b = json.loads(json.dumps(body))
    if _THINK_OK.get(model, True):
        b["generationConfig"]["thinkingConfig"] = {"thinkingBudget": 0}
    for attempt in range(2):
        try:
            return once(b)
        except urllib.error.HTTPError as e:
            if e.code == 400 and "thinkingConfig" in b["generationConfig"]:
                _THINK_OK[model] = False                  # 这个型号不支持关闭思考：去掉再试
                b["generationConfig"].pop("thinkingConfig", None)
                return once(b)
            if e.code in (500, 503) and attempt == 0:
                time.sleep(1.5)
                continue
            raise


def _gemini_text(model, body):
    data = _gemini_post(model, body)
    try:
        parts = data["candidates"][0]["content"]["parts"]
        return "".join(p.get("text", "") for p in parts).strip()
    except Exception:
        return ""


def recognize_gemini(audio):
    scr = "简体中文" if OUTPUT_CHINESE == "simplified" else "繁體中文"
    if LANG == "ms":
        ask = ("请逐字转写这段音频里的马来西亚马来文（Bahasa Melayu）语音，用马来文拼写输出，"
               "不要翻译成中文或英文。地址里的数字请写成阿拉伯数字，例如 No. 12、50450。"
               f"常见地址用词：{MALAY_WORDS}")
    elif LANG == "mix":
        ask = ("这段音频是马来西亚人说的，华语、马来文（Bahasa Melayu）、英文三种语言可能夹杂在同一句话里，"
               "例如一句华语里夹着英文单词和马来文地址。请逐字转写：华语部分用" + scr + "，马来文部分用马来文拼写，"
               "英文部分用英文拼写；每种语言保持它原本说的样子，不要翻译，不要把它们统一成同一种语言。"
               "地址、电话、邮编、金额、日期里的数字写成阿拉伯数字，例如 No. 12、50450，其余按习惯书写。"
               f"常见地址用词：{MALAY_WORDS}")
    elif LANG == "zhen":
        ask = ("这段音频是马来西亚华人说的，华语和英文可能夹杂在同一句话里（例如一句华语里夹着英文单词）。"
               f"请逐字转写：华语部分用{scr}，英文部分用英文拼写；每种语言保持它原本说的样子，"
               "不要翻译，不要把它们统一成同一种语言。电话、金额、日期里的数字写成阿拉伯数字，其余按习惯书写。")
    elif LANG == "en":
        ask = "请逐字转写这段音频里的英文语音，使用英文拼写和标点符号，不要翻译成其他语言。"
    elif LANG == "auto":
        ask = ("这段音频是马来西亚人说的，可能是华语、马来文，或两种夹杂（例如马来文地址里的数字用华语说）。"
               f"请逐字转写：华语部分用{scr}，马来文部分用马来文拼写，不要翻译，不要输出英文。"
               "地址里的数字不管用华语还是马来文说，一律写成阿拉伯数字，例如 No. 12、50450。"
               f"常见地址用词：{MALAY_WORDS}")
    else:
        ask = f"请逐字转写这段音频里的普通话语音，使用{scr}和标点符号。"
    ask += "只输出转写出的文字，不要添加任何解释、说明或引号。如果没有人说话，什么都不要输出。"
    if HINT_WORDS:
        ask += f"可能出现的词语：{HINT_WORDS}。"
    wav64 = base64.b64encode(make_wav(normalize(audio))).decode()
    body = {"contents": [{"parts": [{"text": ask},
                                    {"inline_data": {"mime_type": "audio/wav", "data": wav64}}]}],
            "generationConfig": {"temperature": 0}}
    models = []
    for m in ([MODELS["gemini"]] if MODELS.get("gemini") else []) + list(GEMINI_FIRST):
        if m not in models:
            models.append(m)
    last = None
    tried = []

    def attempt(m):
        nonlocal last
        tried.append(m)
        try:
            text = _gemini_text(m, body)
        except urllib.error.HTTPError as e:
            last = e
            if e.code in (400, 404, 429, 500, 503):     # 这个型号现在不行：换下一个
                return None
            raise
        if MODELS.get("gemini") != m:
            MODELS["gemini"] = m
            save_conf()
        return text

    for m in models:
        text = attempt(m)
        if text is not None:
            return conv(text)
    if last is not None and last.code == 404:           # 别名都不存在：向谷歌查一次现在有哪些模型
        try:
            m = pick_model("gemini")
        except Exception:
            m = None
        if m and m not in tried:
            text = attempt(m)
            if text is not None:
                return conv(text)
    raise last


def recognize_cloud(audio):
    """按顺序试云端服务：首选的 → 另一个；都失败才报错"""
    global cloud_note
    order = [PROVIDER] + [p for p in PROVIDERS if p != PROVIDER]
    fails = []
    for p in order:
        if not api_key(p):
            continue
        try:
            text = recognize_gemini(audio) if p == "gemini" else recognize_groq(audio)
            cloud_note = PROVIDERS[p] + (tr("，") + tr("，").join(fails) if fails else "")
            return text
        except Exception as e:
            fails.append(tr("{p}失败：{r}").format(p=PROVIDERS[p], r=why(e)[:28]))
    raise RuntimeError(tr("；").join(fails) or tr("没有可用的密钥"))


def add_context_menu(w):
    """给输入框/文字框加右键菜单：剪切、复制、粘贴、全选（Linux 默认没有）"""
    is_entry = isinstance(w, tk.Entry)

    def selected():
        try:
            if is_entry:
                if w.selection_present():
                    return w.get()[w.index("sel.first"):w.index("sel.last")]
                return ""
            return w.get("sel.first", "sel.last")
        except Exception:
            return ""

    def delete_sel():
        try:
            if not is_entry or w.selection_present():
                w.delete("sel.first", "sel.last")
        except Exception:
            pass

    def do_copy():
        t = selected() or (w.get() if is_entry else w.get("1.0", "end-1c"))
        if t:
            w.clipboard_clear()
            w.clipboard_append(t)

    def do_cut():
        do_copy()
        if selected():
            delete_sel()

    def do_paste():
        try:
            t = w.clipboard_get()
        except Exception:
            return
        if is_entry:
            t = t.replace("\r", "").replace("\n", "").strip()
        delete_sel()
        w.insert("insert", t)

    def do_all():
        if is_entry:
            w.select_range(0, "end")
            w.icursor("end")
        else:
            w.tag_add("sel", "1.0", "end")

    menu = tk.Menu(w, tearoff=0, bg="#2b2b2b", fg="white", activebackground="#2FA572")
    menu.add_command(label="剪切", command=do_cut)
    menu.add_command(label="复制", command=do_copy)
    menu.add_command(label="粘贴", command=do_paste)
    menu.add_separator()
    menu.add_command(label="全选", command=do_all)

    def popup(e):
        w.focus_set()
        try:
            menu.tk_popup(e.x_root, e.y_root)
        finally:
            menu.grab_release()
    w.bind("<Button-3>", popup)


def why(e):
    if isinstance(e, urllib.error.HTTPError):
        base = {401: tr("密钥不对或被拒绝"), 403: tr("被拒绝（密钥不对或地区不支持）"),
                429: tr("额度用完或请求太频繁"), 400: tr("请求被拒绝"),
                404: tr("找不到模型")}.get(e.code, tr("服务器错误 {code}").format(code=e.code))
        try:
            msg = json.loads(e.read().decode("utf-8"))["error"]["message"]
            return f"{base}{tr('：')}{str(msg)[:40]}"
        except Exception:
            return base
    if isinstance(e, urllib.error.URLError):
        return tr("没有网络")
    return str(e)[:80]


def eff_mode():
    """实际使用的方式：没填密钥时，自动/云端都当作本地"""
    return MODE if (MODE != "local" and have_any_key()) else "local"


def use_preview():
    return LIVE_PREVIEW and live_model is not None and eff_mode() == "local"


# ==== UI ====
ctk.set_appearance_mode("dark")
ctk.set_default_color_theme("blue")
GREEN, RED, GRAY = "#2FA572", "#D9534F", "#555555"

# ---- 木框藤蔓皮肤：图片当窗口背景，真正的按钮/文字框放在图上对应的位置 ----
SKIN_SCALE = SIZES[SIZE_NAME]   # 窗口大小：在设置里选 小/中/大（0.32 / 0.4 / 0.5）
SKIN_W0, SKIN_H0 = 1200, 896
SK = {                      # 各元素在原图（1200×896）上的位置
    "pill": (454, 183, 750, 274), "gear": (963, 130, 31), "broom": (1052, 131, 31),
    "text": (172, 338, 1040, 648), "toggle": (793, 704, 890, 757), "status": (215, 692, 770, 765),
    "min": (432, 50, 20), "close": (498, 50, 20)}
F_PILL = max(9, round(24 * SKIN_SCALE))
F_STATUS = max(9, round(22 * SKIN_SCALE))
F_BOX = max(11, round(27 * SKIN_SCALE))
PARCH, INK, INK_DRAFT, INK_STATUS = "#f1e2bb", "#3a2a16", "#8c7a55", "#5a3f1e"
SKIN_B64 = """
/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsKCwsNDhIQDQ4RDgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/
2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBT/wAARCAKgA4QDASIAAhEBAxEB/8QA
HQAAAQQDAQEAAAAAAAAAAAAAAAECBQcDBAYICf/EAGUQAAEDAgQEAwMIBQYJBgsCDwEAAgMEEQUGEiEHMUFREyJhFHGBCDJCkaGxwdEVI1JichYXJDOC0kNT
c4OSorLC4QklNGOE8Bg1NkRFVXSTlKOzRlRkw/EnVmV1hZXTJjdH4vL/xAAbAQEAAgMBAQAAAAAAAAAAAAAAAQIDBAUGB//EADIRAAICAQMEAQIFBAIDAQEA
AAABAgMRBBIhBTFBURMUIhUyUmFxI0KBoTOxNFOR0cH/2gAMAwEAAhEDEQA/APA6EIXPOgCEIQAhCEAIQhACEIQAhCt7gfwajz4JMVxJ72UFPK3RCBtOAbO+
A/ArXvvhpq3ZY+EUlJQWWcBJkTHIcpfylkoXx4OZGxtndtqvcAgdr2Fz3FrqAX0izLlbDsy5Or8AmhjgopYXU8MTQAAemnpcWG68KYpwYzhhmMV2HtwOqqnU
khjdNG3yPHQgm17iy5mh6nXq1LfiLX7+DDVcp5zwcQhSGKZfxPA5THiGH1NG4Ej9dEWg252PI/BR67Sakso2e4IQuqy3w2xnMUYqPBFBh9tRrKvyMt3AO5+5
VnOMFmTwSlnscqhWnh/DHAZJmNbiFbjDo7eMKOMNjN+VndO/MqXo+GeV6irdS/ovMDqnw/E8KAOmfp5B2llzb4LRevpTwsv/AAEsvbnkpVXXh/yfpI8iVVfV
yiXG6mAPpaZh8sRvfn9IkC3xNu616Dgvg2I13h0GYCZ42kvo8Rp3RyB3q2wIA9yu7AcUhwyNuH4pD7PXAaYNQ1U7gB86M/SPoeXZczX9RcFFad/zwYb42xSc
VweQ8QypjOEgmswqsp26i3U+F1iR62UUvb2bc60GU8DnxLE6ltTE0WDHsuXOOwaPX3LxzmvHoMx4xNW02F0mERPJtBSNIB35u35+6wW7oNbZrE5ShhLyVqsd
ngh0IQuuZwQhCAEIQgBCEIAQt/CMBxHH5jFh1HNWPHPw27D3k7D61LYxw4zBgjWuqKHxA4X/AKPIJCPeBv8AYsbshGW1yWScPGTml1OS+H1fnWlxeppXtjhw
+nMriRcvkt5WAeu+/Rcx4by4t0O1Dm3Sbj4K2OEuIVOCUVRA1gilmnDpWEEPc0AWDgTy+pa2rulRU5Q7mG2eyOUVM8GN5Y4FjwbFrtiD7ki9DcRcy4dgWDSN
xHBaGqnqwREwR7Pd3c702/Bee3uD3ucGtYCb6W8h6BNLqHqYb3HArn8izgahCFumUEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQ
gBCEIAQhCAEIQgBCEIAQhKAXEAAknoBdAIhCz0NDUYnWQ0lJC+oqZnBkcUYu5xPQJ25YMCF1mM8LMz4Bg7cTrcLfHSE2eWOD3R/xgclETYMygw+OprZyyWdp
dBTRC7j+88nZo9Nybche4xRtrn+WSZCafZkUhOiLBI0ytc6O/mDCGkj0JBt9Slo8tyV2Hmrw6ZtaI23ngA0zRG2/l+kOe7SfcruSXckh0IQrAEIQgBCEICey
Jlk5xzdheEFzo4qmYNlkYN2Rjdx6226+oXacVuAGNcNTU1bJBiWERP0+0MbZ7BfYub29Qut+TjlOmpoXZkfWtfNLqp2xMbcQ2O4f1uduX1q7c04rFjNHLDLU
skdNE2Mwv+kOVx0cLAeq8vq+qyo1SrgspdzRs1DjPETwlqH7Q+tKr64250wTC8Ply/g9HSe2VDA2plZCLxtI8wB6E9PiqFXe01zvrVjjtybVc3OO5rAIQhbR
kBCy01JPWytjp4ZJ5HGwZEwuJPwW+Mq407lg9efdTP8AyUNpdwRa7bhvwjxzipFi36B8CSpw5jJH08zi0va7VctNjuNPLrdcXLE+CQxyMdHINix4II+BXpn5
EsslFiuZalhLbshY0lh0kguNr8r78vzWlrb5afTyth3X/wClJtxi2jzzmDK2L5VqvZ8Xw6ow+W5aPGZZriNjpdyPwKil9I855awnMVDPQYhRx11NUNsxj2gk
tdy9x6d15Pqvkw4lLnaqpIKpkOAteXtqj/WBnVob3HK5XL0fWab4v5fta/8An+DXhqIv83BRiFNZ0wWDLmasUwyme+SCmm0Mc/5xFgd/rUKvQRkpRUl5NpPK
yCEIViQQhCAEIQgBCEIAQhCAEIQgBCEIAQhPiifPKyKNhkke4NaxvNxJsAgOgyHw8x/iXjjcJy9QPrqsjU6xsyNv7TndAvUmUPkDU0cUU2bM16X85KXDIwLA
jlrdfcHnturR4B8NaXhjkNmEy0tsRrGsqa+rjeBKJebQx1rgN7cj1VhTVMUF4q2YiQgiOcSFrJm9SB0d3HT3FeO1nVrHNwoeEvJ36NBFJOxcspZ3yGOHDXaf
0/i4d1/pDP7iZ/4DvDRrXF2YcYAH/Xs/uK3nPwx17Vz3C2/9IcfwWNrMNcxpFW7/AN8VzfxHVf8AsZu/R0/pKoPyGOGmgEZkxY3H/wB4Z/cWA/Ig4bWuMx4q
R39pZ/cVv+FQatq1w/z5TfZcLeRqljc48i6c3U/iOq/9jH0dC/tKSqfkYcOmMkbDmHFHTaSGA1MdtXS/l5XUNw+xCHA8AoqWCJsBpQaeRgFtMjSQ8fGysx/F
PLcjqtkOD1dX4T3eFLC3VHNGLDxASRZpN7X6C/VefMzZtp6HOdXWYVTGmocRm1yYf4zZiZCbFzbX37j3rP8AJbqouFssnB6npofHuq8F/wCIZgEFfI0ubois
xrRyGwP4lbba11YBJUh7i8XbG02cQORJ7dly+FYLW4hUuxF8LH62tmZSB41yOsLi3YE8wuywTCZKh5nr7wyO3IlbZ7j0AauBqIRq5Xc8mk8nOZwqMMhiqTWw
QCGJlnQuYC59+TQDcuJ5W6rix8lXIlZlv+UOYsdfl6okY+rqKSkmj8OmYd2ssbkuA526khWrnzhlT5zwprI5nUGIU58WmqC+7o5ByJt0+tUNi7aqlmkocwBl
NWYRZ1RG7cTvvdk42t4dhcd3c+S6XT9RJL+nNpnoOmql7vk5ZDYHwtyrlurfjLqesr2Pk04bhlaWunkPNhc0ADWeduTRz3XSe3Pp8TdU17qHEcVidqgoIaQV
zKS29/Df+quP2pA70AXJ04r8xPq8QDMVptV4onUjYyY4uvlcQ4uPMkW7dFZHDGry6aD9EvjbR1kpdGyeNxDJnW3adW7ZO7XbnoSurbZPO+cstHbqqjLhrGSG
yrLimOvqcRxESVGJYhUOqX1EjW3lc7kCGgBu1gAAAANl1WGZexvA8Vq8UwLH8Qy1iksIje/DZi0StBuA7Qb2B7G45rFhkcGSallNio9lih8sVcReNzBsNRGz
XW2INh1BWKjxnEq2urBhdZT0+GukcyEtg1ucwWFw69jve1wuXK62VjlDg89DRah3vC5N2bJU/FmplGPY5jE2O4e4ahXVfivYH/MkZIRqLXW27EWI2UBjNFiG
SHHCs10/6QwlxAZiD22sfoufb5pH7Y2v2V38PMDoMHwqWsmqJJcQqrePUVL7veG3DfcBc2AAC280YXheYcMmpZJmN1NLBqsWm45EEbtPZVdzlPE2ewhp81Ym
uSlMn5FwrMOPz4TjmOV/smJ0xp8PngdGGTsIvJBJcH9YQARy1AHqFLM+Qtkl25x3FwDvs+P+6uINDJkfEqnCqmVzsDknYIqmN/moJQf1bmuPQEAtd0OxXoHh
7nA5igdRYnixpcagZqffQ2Oqj6TRbcv2m/RJtyst3576I/05YRrV6apPbKKK7PyDslXsMfxYf52P+6sR+Qdk0vDRmLFm/wBuI/grvdT01jqzAQ0cz47APuXJ
YlnLDqmOKDAMUlxfEZiQ3VI6OGBoteSQloOk3Abp+ceRG5WN9Q1S/vLW06amO6aRVFZ8gLCZKtxpc5zw05PlZJDG9w952THf8ntShpcM9G3/ALKz81ZmTMwM
nxLF8PxKsqcSfCIZY6h7dJs8EOaAzkLt2G59SuygdhrjYtc6/V7Xu+wq34nql/f/AKRFWm090FZGPDPNmKf8n9Wtcz9HZ1oXt31mrg0+62l3vUe75AuON/8A
tlg/v8F1v9termVGGxPDRSgk9oTv9iXEcfwPBKCWtr2RUlLEAXSyw7C/IctyegG5Vl1fVdt3+kZPw+l84/2eRcR+Qvi2E0E9bWZ3wKlpIGF8s0zHNaxo6nzK
tY+EFJgtQanF8TNRQiQNghhhdHLV35AMJ1Nv0HO3ZekOJ2b6fF6uGsrqV1PTMcf0XgrYx4sj+k0zerz9FnJg3O653IXD+XH8afiGKu8bEZDqJDS9lLGfott9
Lu7mTtyW7DqGocczl/o0npa5TxWuBcj8KcRx2npqdtRSYLSWAGHUzXPdG3leZ7LXOw2BHxXUUPCnD/aaoz0dHUYdCZKeJ1PSFpl0EAynUS7c6m8x826trCW4
ZlmhZBRUsjIwQSWQuJcR+1tuVXU/EbFMt4bU4FTYTE55mkJqauTQyVhe5zbBo1XN9+VvVcK2263Kq7jW1TVahShMI4Q4RgLpZ6bDWanu1Pe5wLmg25nqBsLd
wuM4n5KwV8hFFO6HMFM3VFFDBqleDsGkAWsbEeZXDkzO9BmSBs7GhlW1w8eikID4yRZzHDqCOo2OxWCDCnMz/jXsnh1EbKSn/WTC9hd5A+A2+C5tF13z4tby
jgaXTfLeoTKvq/kvS59y7SDEswS0rgNcLHUjS6Jx5/N7+9RsHyBKSVpL88SsP/7Pv+K9HR1eKRR6JakQAcjGwD8lk9rlIGvF3A/2Gn7V3Ia/U1LbCWEes+io
fG084u+QBRAG2e33tsHYfb8VBR/IDxtzm3zlhRZqFy2mkva+/wBJermVMpaLYrOfUTD8kESzOsMRqHO7CX8gsy6rq1/d/pEPQ0ejzsz/AJPWjeCRn23vpGj8
VlH/ACd1KRcZ6cR+7SsP4r0H7BM8HVWVR7frT+Sa3DHtdY1NVc95TZV/FNX+r/SH0VHr/s8/D/k7qW9v5bzO9W0TSPvQf+Tvo2nzZ3mF+X9EZ+a9AHCnNYbV
U7fTxisgoixmltdKffUFT+Kar9f+kT9FR6/7PPbv+Tzw+MebPUwPpSx/mp+P5AGStAL8x4s4230vit9yuF1BNpFq2ot1DZ73ThS1EcYaK6o/tFrvwWN9S1b/
AL/+ifo6V/aU9/4A+QmmzswYyT6yxD/dSn5BfD9h82N418J4/wC6rfa6tjJAqw7+Nl7fUQh+I1tOL64X/vbi/wB6r+I6v9bJ+kp/SU+PkH8PCL/pvHNPfxmf
3U0/IU4cg747jdv8sz+6rjZilcWNDqdjz10uBH2gJwxapbfVTADrYA/cU/ENX+tkfR0/pKaPyGOGreeP40B/lmf3FlHyFOGZH/lBjX/xEf8AcVxMx2Jp80Ok
9tBTxmCicdLjGQem6fiGq/Wx9JSv7SlH/IX4b38mO40e/wDSI/7ixn5C/Dy1xjuL29aiP+4rzOLURbYSwgHpqITG1tE0lwmprkfSff7CVH4jq/1sj6Wn9JR7
PkMcO3i4x7Fne6pj/uJ7PkK8OnkgZgxa46e1R/3FdjsVo4SNUsR9GxkrDLV0s0niimfM/wDaZFZPxHV/rZP0lP6Sm3fIS4eN2OPYuD29pjP+6sf/AICnD0/N
x3GH/wAMzP7iuvx5XbtpAz+Nw+4BYX+MDe8MQH7DL/en4jq/1sn6Sn9JTsfyDsgul0nGsa09zPGP91ZXfIN4eNNjj2MX/wDaY/7it7zygaql5b2GkfcFlbQQ
vG73P/ieTZPxHVf+xkfSU/pKhHyBuHgHmx3GGn1qYx/uLGfkH8NgbfyixYEcx7VF/dVxtoKXkQCPRpTv0RRy/wCDDgOhCfiOq/Wx9JT+kph/yE+Gke78y4ow
fvVkQ/3Vi/8AAe4W/wD6VYifdWRH/cV1nBKVhuQ0D+EH709uHQMdcke5kTfyUfiOr/8AYx9JR+kpD/wH+F52bmPF3n92oYf9xMf8hzhqOWYsYH+eYf8AcV4u
oYHDk4g+77ljdhdKNi259SQp/ENX/wCxj6Wj9JSQ+Q1w4e0luY8Y+E0Z/wBxQuI/INyzPWPNBnWspqawtHNDHI6/U32XoKTCKd7vIXM/hlcEPw0gACqmb2s+
/wB6uupapf3/APRH0lD8Hnb/AMAPB3cs+y+400Y/FPb/AMn3hrj5c9TO91NH+a9CNw57BtVSPPd7h+SDTzxDaZrh2c1oVvxPV/r/ANIfRUev+zz83/k9cPed
s9S/Gmj/ADSu/wCTwo/o55kJ/wDZWH7ivQEMswGmWBk3q0hPpaiGV+l9O6Bze5uD9RU/ier/AF/6RP0NHo88u/5POlDbjPL3d7UbdvtWtN/yfkUdrZ0ed/8A
7m3+8vSslHHJu2WeJ3TS8hAjrmi0dSycDpM38U/FNX+v/SI+jo9f9nluo+QYyE2/lg8k30/0Ib/6yksp/JDoMvDRW5ghqqqWxf8A0QEtHUC7tvvXoetbVSGL
xKaQuYdTTHLfdYHwsqXukOGyRzG1pGgX+Jvuj6jqLI7Zy4H0dK/tKVxX5GmBY/M+R2Mmnk06GuhpmRgDpsDufVcvDwJn4CYjFilNPSY97VNHTH2mFzJImOdY
aXA2FzzPuXqGnnkjaAKOVxHIue1v4rj+LdFWYvlerc2j8IwR+OHtl1G7CHt2t3asL1t8oOuUuGYrdFVKDxE3sdwGgoKCWnjhbJZpM7y0OEhPJhHK3oqdz5lX
L2d8BxXDpTSe1ULHC8OkPpZA0kDYbfdzXa5lz9W4pF7FgsYmrHsaZKoAeDTEtBuT9J+99I+NlAYDwfZiEFzSMnic8ulqqi3iSuPziT1v23XJ0cLan8kpYw+D
zml6bba93ZFcYT8hevxvCaHEKbNtG2Grp4Z2tlgIc3UAXA79AdvVWLkn5FP8knVsjc04dWS1MfhCWpw4PMTb3uwl40OvvqG+yujDMLpsMoqelhLQyGNsbWgk
WAFuSc5kDD/WWPq5dufU9VNbXLj+D1Fejqjzjk8hcWfk01eC4oyKrqqenqZtocXY3TS1bu0gH9W89+RWlk35HFZnWCUU2dMJo8Rp9qrDayB0c8HqRr8zT0eL
g/YvWeYsv0mZcNnoqmo8SGRpaWvIIVDYvljFcm4jHvUVtNSu1U9RSy2q6TsYnn57P3HXW3T1G7ZtUjFPRV5ykRg/5PfMLuWcsGd7onf31u4X/wAnriDpHtxD
OlEwbaDS09/ffU5d3lnjIREIa+GDGnNH9dSyMpKr/OQSWbf1YR7l0buLFI5jnQ5cxbWRYePNT07L/wARefsCh9R1nbP+iFpdP6Kwf/yfFNH87PJBvb/ozP7y
53N3yOsrZGjH6W4jH2lzdTKCjpG1FU/3RtJI95sPVd3mTinU4i51McWbh7CLHD8ABqap3o6cjyf2Wt965bDMNxfFXPiwqibgsEnmdKW+01cn8RvYH1cXFWhr
tV3lP/SD0tLeIx/7OUy9w9OWoWvw3EJ8Fo2Eukq610YqJe9wBpA25FzrKbkpqHEA1oqcZxyxtema4Mt6Os0KxcA4NPbUtqKqJstRbeprXePJ9R8o9wAVgUuR
KKnY01c5qDa1pJCAPgOS0rb1OW6TyzItFV3lE8x5m4a4Pj8ULqjBcfpnR3d4zXCRxB57En3rlsK4L5bqsTDRjFRVsvvh8p9kqLfuuc0i/vFj6L2LJkfB52kA
RW6+G5wP3rlswcJcPxZkjGPD22uGS+Zw9Q7mPfdbFWvnGO1SeCZaKrvgrjAfkucJ8feyBuZ8boK886DEHRwzX/d2IePVpIXXYX8ibh1RVLZavFsQrYwDeCSq
Y0e/YLksXyviWXQaespxi9Fe7Yah3nb6xydT77H1WfC89y4eWQUePVmHuZsaDFom1DW+g12eB2s4hTPV6l9rHgj6aqPeBZdD8mHhhhjtMU1aWC3kGIOaPsG6
3K/gRw2ipnNppK7DZ7XbNT18jj9RuD7lxLeJ2KRhxmZgNYG72DpoSfW1ytKp4u14NmYJgjez31kjwNuwaFqbrZcuRk/orwQGf+DzKdrnRSU+YqZlrRVrGsks
OWl43vudim/J8xOjwFuYKOihdFSMqmEQ1Dd2O0WcwnbcW5+oWlmTinilfB4VRjOG4ZFI4NezCKfU8MJAJ1vLiDbqLKVwKfCaDB2U9DEXUjb6XB25v9K/V3rd
WvnN0/HLP/8ADzfVrIJKMEWfiObKJ9FIINcNTGC6IONwB9Kx+0D3rlavHI4aFzy4tEtm35HSOf18vgVzMlVFA7xnTTMgYb6XEFx9Bf7SuMkpMfzW2SsppoIK
bxHxMaSbgNNthuAO1lzqdNvZwqNNZqZbYGaiyLw84h50xyXMuNvy+YvCjg0zNj8d2k63EubbnpH1qwKH5IHCyujZLDmnFKiMi+qGZjh9YaQuGoMExnDKUxez
UFTEPM5tzdxPMkuBuU79IUmGv8Sqwn9Fyj/DwB0F/dJEfvXfd90Uo1zaSPaU6WFcErI5Z37fkacLr+bMuMAdbytFv9Rc9XfJk4V0+Yo8LgxnHquMFsVRWxzR
+FBM8XjiPkuXOA6crtvzUKOIGOYa3x6DGW10RsG0+INFSASbAatnjn3K7+lwqOpyLXYa2Z7aiUiQ1BIBdUX1+JfncOAPw9FrW6zVVJN2Pk09TdpqWkorJKx/
JQ4Q08TPFhxSZwABPtThc9+aySfJN4SOheGUOKtcWkCT2x3lPfmp/IOasNzZQ0kJbIzGPZGy1FM5rmkOBDXEE2BAdvt+0F136PY3cwyCxt8//itWWt1MXzYz
twp01kFKMUUpH8jLhvI7SMXx9pAudUsf91cTnL5EngxyTZXzPHUG7nMpcUj0G1/KBI3bvckL1HHCQ7S2GUnpd4N/tWtUxOqZjC2OSNjSBLMHB2n0Avu706cy
s1fU9TGX58/yUloqHxg+bGbsnYtkbGpcKxmkdSVce9r3a9vRzSNiCoVfQnjNwtoOJmTH0Aw1lNiFFG6ShmDh4hktctc7rqPP1Xz7qqWaiqJaeojdDPE4skje
CC1w5ggr12i1i1cM+V3OFqdO9PLHhmJCELommCEIQAhCEALuuCGX35k4oYDTMc5jYpvaXvaRdrWea+/rZcKrN+TrVx0XE+jllc1kfgSNJcLjctWvqG40za9M
zUrNsU/aPcs1FLDO978Wr5ZTYOMZABNuuy34o5jHpfW1VRCbHTI0HS4cnNNtiFoR4rRyVDyJ4gHHpTmykWVNEdnSwE/+zFfNm2me07jv0g+nMcc1I6SR/lZJ
A0Br/Sx5O6lvxGyfFWyAEexVHcXjH5qIxzE6Khw2okYYpGtaXGJtO4arbi3qOYPRReEw43jFMKj9KlsDhqa2kEbnBttruIOo+4BY7JRhHMuDT1Gqr0qzYzr2
1rnc6GUj+Bv5qr+LvEBsEFRg0UUkMTS1uIFgAe8uA0UzLdXfS7NIH0lIVGfJ8CocZp62VsuIUFMauB+kD2iMnS24/aD7NcB6HqqywCifmHOtFSTuMlPh0xlq
aoknxap+8jzbmRuR28oWzTFNb2Y/qFfGKrfc67C+HxfhtPiONiGarlaHezSTBsEA6NDB847WuQeW1lyjMJjxrONbVSxRxw4c/wBlpmsaAxnlBe4AdSTb4K+3
yYZBA3woxZjbWdGbm3w5qmauWOgzzjlC86faZvbINW2tpYA4Adw4cuxWWM24ywcvrCcNOlDtnkng0llDIdXki0B19xZx/MLscDzJWUpAfUOniLdI8UB5bta4
vdcqHkUMQbpdpL7kHvb8vvXDzcT34fiOJxMw6SampZTCJWPbuQATe52tf7FzJU2Xv7Dx9cJ2PEFk9Ax43K6QCaJhuLa4xpuOhFufxVY8dsr4XmDCabFPaqam
xaiOqB1U7SJ283RO/aBO47H4quMS40Y7iNHH+jMPbTSTO8OB079bpPUNHTrc9l0eVcvVldUiqrZ5sTxB4888huBfmG/sgdgslWjt08la3g7ek0N1kk+2Cysg
5Rwutyfh9TBSOmjqoRJeoYQ9t73b6WN1wPEfhVV0Uzq/D4GyEjQ5ridE7Bvok7EdH8wrYwehqqOkbHJVhxG9nkm32rl+J9SZMFiwuOtDp8UnbSWib5mxbulN
77eRpF/VbULZb+/B7C5xrpcp+Cv8q5lxTFMIZEzD5MVgYLR1VTIIjbkWOJB8QjlqGx26qxshZhwKJklJUUowzEo4zLIypsWvY0buY/kQOvIjstTD8PbhtCyM
RhlK2MNjhiAHlHQA8hbr9Si8YwHD80QyMqqd7Ioh4jbvD9Tm76Re1yRe47Ku9SljsjxsOr3RnnwdNXcb8sRyuib7RUxN29pp6R7oh/atuPVTmFZmpsw0MdXQ
Ubqqllvomj0lpt8ed+ipx8R0lsJZJAwbx6NP1j8lJZMzYzI+OHUw/ojE5BHKxov4M/JsgHTV813wKtKMHwu5vaTrMrbtliwmdzm7K8ePUMlsIk8bQWlpaC2R
tt2ndUm6SqyjVRU+JiohoGS6qLENvHpH9ifs32cOa9IjMAe0E087dJ6xkFchnukosy072GklfO5pYWGAlsgPMH81ELNv2s9TKG9fuQNLxNIw+SLGvZoC5hZF
ikNMHU0hIIb4mm5iJ63u3fYricl59bS0lMyo/WRsgZStMW/hOYfNZ24N+477Ln8xYdi3DQCem8QYe7yNo6k6XgddBPz2+hutTDcwZdmjbJX4VWYVWPGozUcb
2t3/AMmbH6ltSqUoHA11EtTiGcNFt5ExR0eeGfoyRtZ+l3aKiB0TmtiDGutI11tg3YEdbjqrarqiow+F01W/D6OFou59RKWNt7yvL9PnLAqLEWy4fjGOPq3M
DNNNLKHPaOhs0Hmt85nfWSB8GC1FTUN+bUYrJqIPe8hd9gWL4eFwbWjjOmv4+5b2IcS5dcn6Egp8S2LTVv8AEjpGe+Rw83uYHfBVlj2eKzFa81DaqPGcUprk
1bmFlBho+l4Udzqfba+7j3CxU+Wcx53mDqqeWohtYwQFzIR6OebEj0Fl1tRwjrKfBwyCoY2QAaYYorMZYgiw6i43CslCPk3Jq2UXkrzCch407Fn5grsRvNMw
lrZ2h5Df2bHkfQcvVWvgGP12UMObLMyKWhsHS3Y3Vpt/WMcy2qx5sIvbkdrLl6CHFm4ni2H4vOJql0IqIZHxtjDmXs8ADbZw+0KMyyK7PeOVZpairZhDXezw
Mp3hrZdJOuQkg8zsD2Cwy+SyTTfCPLUfVfUOCfY9ARSYlVMZNEynMUjQ9r2kEEEXBBuoDMWSpMxwSieGP2hwLWSgtbpKlcObU4fQ09HDQltPTxiKNgkuQ0Cw
36+9bDHVbgdVGWe+axWJScHwex58lSU/CjFZMUYyohbFJHsysikIcB6ObYhWDlTJNbhMtXNV4tNUzTtYzVI67gG3sL2vbc81NxyVLCbQhnumH5JHy1YJsxo/
zp/JXnZueWYlXFS3Y5MjsHgPz9bz3KeMMpoxfwWgjrYb/YtYU9a55LqgNZ0DG3+080w0DZXHVVSEjmL2WLJl/wAm62maTdrGAeoAH3LFLBA5xe8sY48y2T8l
rDDaO/mLnHudRSuZh0A+dGD3NyhOTKBRDbxHPP7r3bfUjxKCORp1NB/6x5/O6xtqaJvKMu9Wxk/glbVUwsWU8rj6QFAbD6rDg0/rYT7j+YSOdRWF/A/1Ugqo
nN80Erh2MaZ7TTW81O6w5aokA/xKMNtqhaPS35p5ihLBoqNBP+Lm/wCK1HzYa82fDHf99lvwSmHDXt0ujptPwQlmX2J9iRV1Qb3BBH3J7KeWOw9rfbu9gP4L
GMMo526Rpa3oI5bfcVlOFFoAjnqBbp4oI+1MlRr46ixAmjf6mLf7CkgM7RpcIpLdSHN/NK2mqGyHw6qRoHR8bT9tglMFaTvNE/3tUZGDI6d7dhSl/wDBNb7w
EgrwRc09TbuCD+KxvhrQ3ysgk/tFqx3rQ4AU0YHpJb8FHBJsiqY87wTEfvNH5oMkBPmp33/yYWqZ6oXHsZcR2kuljqKonekPxemUMG40sB2hkae4SSEPaRod
8XEfitTxKoO2pQD3MiUS1m/9GJ9zx+aE4Nlu/KIAfxXWIxsvtGwHv1WIz1jTtSA+94/NIZ6mxJhijP7zifuCEYNuGO1mjT962GNc3lY/BR7ZpbtPiwtNvotK
zNZLMf8ApTWfwsumSMG9rd1BB7WTyXEXu4Aei0/AbbzzyS/Z9ycaeAt3Y6T+Jx2VuxGDL4zNZvM0eiY+pidymBH7t7/cliZE1thC0BZPEbGdOgE9uSjJBrip
YxoDQ5/9glIaxp/wU39lhssr6xjT86MemoLC/EmtJAII/dBP4Kck4CaujjDdFHUvcfQC31lYziOgXFNLfsbfmmnEHvN2wk+hZb70rcQv86mnBH7LRb70yTgY
cX70ct/gsX6Sje276d8Q7ujBH2LbbXxO+fHMw/5Ipj8UpAd4pw3/ACTvyTOCUkYYq2luSXQ29bbJzo6aoZZkkJvz0C/4ofiuGHZzy0dnxO2+xYdeD1TiGSUj
nddTd/wTuSbEOG+E0mCd0I/Zb5m/UbrJGa+n2c+nqB3cxzCfvWAYdhttMfhgnkYn2+4pW4Tp/qKqpitsfMXAn3FMhmZtdVNBFRSteOhgfv8AasjMcBYT7FUA
+rCtV0NdCLe2RyAf4yIhI2Kve3d0I9dP/FCEsm6zFXAEw0Er3no4Bo+sla9XWYhWwPjFDTxte0tdrkDrhYX09eW71ETLdWx3P3pXUFQ8AvrpL/uxABM4GCBb
klzCwMdS08TPmwxMs1vuA2XQRUU0cLWPrZSB9GOzWj6gsJwuRzSX1tW8djpamsw6mhJdIXPHeWoNvqBU7slv2CehpGnVJK5xP7cx/Na8xwuCwc2F5PqXH6hd
bJkw1ry5jaNptzsSfrThXsaLxw0xA/YCZAQ4hSsaA2nJb0/VLDi7sOxCn0yUL72sHsbpI+srM3FQQC6GK/vaUyrxhkFNLK2mY57GkiwbubbD4qE3ngPjkpvP
WCYRPVSUsGHvxKrjDTLHIGBsAIuNTzyJt80b235Ku6HKUuK45C2PA20NNT3EkdVUFzJSRs3nbbmFY+H47TVJgoJBUNxGoMk87pIS0yzEF0gvbblYejQpl1AQ
yfRTtLmkaC8XaDpuRZZnqpVfbg8Tqtff8rWML+BuSMLwM1k2HVlD7LVRDxGQxEGGZg2Lm6Wgkg2uD3BVjxQUNJGWQUj4m8tMUWkW7XVI0WaqaXFcOrMMlEuJ
0lQCI4muLZBcCRpNrAFpPW2wV8S4tSMBLa5nuDQquUmsvg9H0++V9WZrk1W2Fy2lkb3B3v8AanOmncP1cBYPh9yxyY3TXJ9pkkPYRrE3HXSuIpqGaU/vWYFh
yzqYMrn1LQ4tA36ED81HYric2EYfJWT2Ni1kccUYfJLI4gNjaL7ucdgpMSYnIbto4R5b+abcrQwKRmJ8Q4mYrNS00WD04mhidMPPPLceIL2vpYCPQvUOeIuR
raq34a3JdzDT5DxvMVKZsfrJ6UzcsOwwtayDsC8tJe4dTyvyHeuc98Cceq5xSRTUk2F6wXYnV6WSwN/YdGBZz+zhYc7hekarEbtdHTTkRgbv1bu/79lz2OCS
DBRJpu182999WxH5/UufDW3RllHjnqblJvcUHF8nfCmUrYY6ySadlvO2cl5Pudsf++yisE4YUzcZqMKxBtNFVtaZaaaSEN8dn0gRy1tNr9wQe6tfE8RpMPil
qZpmU0Mdi4zuADOxJ6hcvjWa6bMslPDhsL67EqaUPpqtwAbG/s55tdhBII32Oy6NGpuk/aLaK6z5U+WvJidwthjgMUFXTRt06dAYACuJr+GlVgdRIaCpdSu5
6aeUGMnvoO31K+DJA9gD6aE35sBBH3LAaKllcSaGB3wC2lfJcM9jOiu1YnHJ5yxPI+NY9TztqsRm0adIdGGRm52Fz2U3wip6aGuFDikBkFZdrH76Yqpp0uj9
A8C47keqvZ2D0U9PJE6giDXixLQLhVRmDJtXhOIVbqOGJjalv6+CYnRNp+a9pHzXeo7BZo3b47Ua60sKWpVRLNblvDaXUx2HNsOZ0OXP5ny3g8tM6UU81KWj
nGHaT7wuToOL2L5ejjpsQhdNG0aQ3EA5kn/v2gh39oX9VsVXHOHEIXROwiMhws6+Jx6Pr03+xY1GyLzkzu6D4kcTg2WcDkr6ugrYT7SyodNFWNZZzoybtPrY
7HtZdLJj1FhwNKJWOex2txkkDb9Pm3vZQWY8SpMwRN001DC612vhmlne09wWtC4qfKZonSVVdC+pY4atVUDFv9ZcfqWVwja/uZ5TU6H5LXOL4OspM+1P8to6
zDcSdhb4o3Q00hj1w1FyC9rwfnN2bsLHsrwy1nerzDBIw1tLBiULQ6ekdE4nSeUjHA2cw9+YOxAK8sVGJeMyGip6KonZILRwMY94P8OrcW7hdLgVdikE0dDH
BVfpGMeJStlYWSNP0mvO36sjYn0B5hZbKYuPfB09PqK9JFVt9j0jT1WM1lWfDqWinuWyyQ09i09gXGxd93vsFklpsUkaI2V01PA3YRRQx2He5NyTfmSVwbM1
5jwegE1Tl6kloItzBSVBfMxnM6QW2JFiee/e67HC8UpcYwymxGidFU0lS3xI5GxE3B/EciOhC58uOx2KdRXqMut5M1VhmICIO/S1Ywt3D2lo+yy8S/KMy4MA
4nVkrJjPHiUTK0PcfNqdcOB+LSvZ+K4tQYdSOkqJGwiNpd/UPv8AcvH3yi8QgxbGsKqoXB58OWPXpIJAcCBv7z9a7nR5SV+PaNTqMc05fgqJCEL2Z5kEIQgB
CEIAXf8AA6qgpOINK+oj8VhhkAZqDbna259y4BbmDYlJg+KU1ZG4sfC/VdvMDkbfC6xWx3wlH2jLVLZOMn4Z9HMNxqtxDQ+CjZHE9gLS599l0UMWJGIub4Gq
1wC8/kvJWUuL9QaeNkGZ5NThZkDnNa4ADfmNlK1/FjEjcDMMwN/MfH1Fw7bGy8FZo5xlhnsIzjNZiz0pXRzQ04e+GgbLI9sbNb3+aRzg1o5crlTQwqiwXBY6
Cjgc5kRc580x0MdI75zyBbmfXYEWXlvKfE6KXN2F1GIYpU+x0rzPIS9zw7S06WtaeZJcu9zN8oqTEWtZhOCythHzXVr9APqRuT+C42s0t85qEFwec6jG2+ah
BZSJbPGA4ZmGSSSppI3uiu2ORg0PYdibEG4uQCud4QwvpIquogaaw+1zjx5HBrpBrtqO3w+CrvGuJWaK6bEi6pgp4AxjBBFAC1rnbXBO97eqfhWesUy/h8dF
R4lFRwxNAAbG3UR6k910dPpra4OMmX6ZprKpOUz0xTVdQ++qnaw87+N/wXEcVMofp+GCtfBYx/4SGX9ZGRyc0gbKqf53capotQx2Z+s6Wxwhhc49AABuU6bP
/EF0ZkdTYl7I9tiPFhdJb1YPwussdPODzk6t9+nitlz7m1LU5pwegnpWFmLROsY6hzhDMx3LzgixG/Mc+y5KlwoVOHPe6dktAx7pZ6gk2qpSfMW/uA7fvHYb
LI3MdRmWKpjrcRqYaCO/tNPNJoklPLSW7FrOQPUpkGO4fVPjfV1fs1PFvT0cd26CNg51hzHQdPetnDh27nOp09Sm3Qu/c7HIOQajFMQ9smgkD9OmGPTvBH3N
uTjt7uSt+ly/R4dTNhjhqdDeYs7c9+fVUTT51p4Y3+Bi9Y0nciOWbc99lhqs+St/q8VxQj90Tlas4Stffg7sdtUcIv8AZQh8rtGG1D2jqXHf6yuUzbidLgWa
8MmxKlkw2kpqd8kLnMcWyzPOk3IB5NHL95VRFnyUE6q3GHn0bPssOIZtfXkB1Tiz2fszMmcPuUw0+O7NfVV/U1uvOMlvnPWDYjiEFNDiDJayqfaKOxBcRv2U
7BRmurmRxNJjja8Nbyt5TqJ9/wCS84OxaDC8YwnFYmVk76OobK/xIX3EZFn7kdiV6XwSujfBBNTSCds5bI2SPk6Pa3181pamn4MOPZng9bpHpbFHOUV/jEBo
2mcu0abnVy091yuL47R4vh0jG1F5Ht2MTHHfm07DmDYroeL+Ix4ZgtVAC4T1MhhiiY0ucbnzWA32FyqxjrvBYPDhxJgADRank5Bbenr3RUmZdB096nM28YZ6
ey1j2N4pgeH1FThUzKiWFjpGnYh1t9vfv8VOMNfIAXUErHDkvLFBmeWnuHSYsL/9TKFKfy7libYVWKsaOV45lSzTZeUe+hxHay14MrMqPbH4hTmfGY2tdUPr
m63Em+ks5gN7AWHxXNfobBqbN7MPhgirJ3ziCrooozZt231ggWBb1seu4XM4LxYhy/UV1S5tbib56azGSQvuJWm7Lk/R3PJcxQZgkilkqDiFf4873TSmJsrN
TybuOw7rDVp7VZJuXHg89VpZ/VOeeEWLnjgiXQCuwVr4a6m/XRDclpHS/UHqCuu4b4PhObsCirfA9mxGncYaymcwXhmHzhvfnsR6FVF/KeWoiez9MYpFfcPL
5xZROE49V4Hikj6XFK4GrsKh8TZbucPmvJtvz091vuMpRw5HemlB712PWsWFSU8bWxzSWHJpjaQPqSSQ1wJAkaB6xW/FecBxDrKUEHMVWxxFw2WSRpI9xSO4
q1jf/tHMffObfaFrLTt9mWT3LKZcGfcmVGbIGt8V8FQ1pY2opfI4NcLOFyORG328wpHKOWZMtUEFHTw00UcTBG2zXDYcuSpyDjLi7B5MxNt3k0H72rfp+M+K
vZd+P0zj0u2MLI657duSqhFPclyX00VoA1GN3xICUQ1xFg+MHvcqiX8VscqR5McY0d4xFdYHcRsdmYdeZahh/cMY/BUWnkXL9hpq8gg1FKHe5xSinqg79ZXU
5PZsZ/ErzxHn7F2tLnZmrR6GoaFj/nCxQb/ylrHf9raPxT6aQPRAoXk3fWPfb9lmyJcOcSS0VUgPvAXnJ/EbFQ0g5lrremJAf7y1ZOIla42dmard6OxB231O
T6aXsk9LxYTUOHkoXPHd77hOOH18TCfBp4/cDZeYJ88vmbaXMEz29jWykf7S0583UpP/AI01H+OV6fTvyweqhQ1Th5quGM+jQbfWsLsMkLiX4w1rhyHkA+1e
WGY/QzAmSpdKen6mQp8eN0TT5YHOH7Qo3klPg/ck9Smlhpx58biYfV0YTQyAG4xyE+8xn8V5dlx+A8qaf3CgclZmGO3lpaz4UT0WnXsjP7nqQuYeeK0snobA
fYVjla1rhqkppGWttdpHw3Xl9+Y2A/8ARq7/AODkWCTMFO5uo0tcCOppJAp+n9Mnv5PUEzIrbQxEHmRIB+CxQ0dPq+a5h7+J/wAV5ijzHA038Gs/+GeLLOMy
wSHzSVELf2nU8n5qPgfshv8Ac9RMw54IMdVO09tf5rYbT1TALVUrh2dGF5ZjzdQscP6X9cUgWw3PdLGbfpBrT01GRqj6eQ49np8vqYtxZ/p4ZCwnEqqMuL4n
Efu2XmccQQ2QacZay/7NVIFvw8Ralg/V5kmA9MRP4lR9NIlYPRDcZffzRPaP3rfmnOxkA2ELnDvYfmqCi4g4lpJbmSex/wDw1rvvWRvEfEo9v5Ryn1dJG/7w
o+mkS8F7DFwRbwngnuW/mnDFW9W2t3LfzVDDibiIH/j1rv4vB/JPHEvFhYsxZjj/AARFPppFeC+mV0Unm8Qtv0GlP1xOBtKb+rwqFj4l5ie7y4ky37sUX5J7
uIOZNJviDrfuxRg/cn00yf4LykjgJB179f1iWMRt5VBaO2r81Qj8/wCYd74tIw/2AfuWH+XuP6jqxuoHulYPsspWmmQeiQKcRtDqj4GRKWU2360n3EledZeI
eKWAlx+ew/8AwloH4LVfxCrN9WZZgOwrfyKn6aRGD0peljOzXvd18hP4JWiEGzaaR39iy8vS5/8AEIY/Hqp49J5nfcscmcKZ+xr6yW/7s5Ch6d+yD1YykkcL
sogPUkfgE92H1p3a1kY9b/kvJIzLTyONhXy26iKdP/TvifMgxLT0/USkKfp17IwesH0VU4W8eBnqTZYjh1R/9+p2+ux+8ryt+lXubthWJu9PYnX+9MGIPvf9
C4of+wu/NW+nXsJHqR0Ok2djdGw/skxj7NSaTEzZ2PUX9p0f5rys+ueHAnB8T2//AAA/msYxYDc4bXs/edQOFlH069lj1ex0D3WbjtG89rsI/wBpZxhYqxYT
UtQP3CD9xXktmPMZf+j1zfdRP3+xMkzDEXG7a5h7Cmkap+n/AHHJ6xflMuP/AEJsn8Fx+CU5aqGN8lJUxHoY5HC35rySc0MjB0VWIxD91sw/3lmizmIW3GMY
jGfV87f95V+mfsbmetRhWIt5OrW+rvN9hWvWw1gABnrG25tZCB+C8twcRqhh8uZsRi9RVVA+8lbsfFbEIh+qzZX2/er5P95T9NL2Fyei3RTPFjVVgI/bFvuC
yOpiRc1s1/3nFee4OL+O9M11Dh0BrW/it2HjHjoFn5hc8/vyQSfgqvTyLJsvR8MQFzLDJ/GVgPg7lscL3D9hpVNjjNjTv/tFED30QX+5ZBxpxxot/KKN/oWQ
n8FHwTJyXHFWzgBraWwH/VrLasmaHGBlv32gFUq7jBmGbZuLxOHdscRWGTidmOS98UJB7RN2+NlP00xkuiSlq3m4pac2/akKwvw+pmcS+koh7yXKlhxAx4kk
4nISf3W/kmP4i43Ed8We30Iap+nkSmdbnDLuIYRXR4nBRteYXtnYYBsSLgt9LgkfFOxXN9PV5XLqAtmr6omKlaN3Pc4bOP8ACDv2suHquJmKSRGOTFjpIs7z
tAsubwzGY8JxGatgxNkU8l9N5GkNvu7SCdrnc2tdWlpPkw34OPq9DHU2Rn6LayTw2fhcEX9Fh8KNoaPGkNz3JHqrFhjfTxBvg0l+wcbrzlV8TMQ8RurMs7d7
7VIsPqWCo4k1Ux8+ZZ3jt7Q78FklRKXLZ1YpQW2PY9PtqJ/KGSUsZ9xctuOCpnaNdXBf0jNl5QZnzwjc47Ob9BNKVldxGcT5cZrPg6Y/iqfTP2Gz1eaGrG/t
LPhEuCznkmrxSWWVzoalltrw6iPdtsqGlzqyf51dXSO/Z8KU3WhJmDxHE68RNuWmCXf3pHT7fJVrPcuXhHPBl/P9XQ1gkpRWUJa1guAXRv1EAHqWu+xWzi+K
a6eURf1YLWhjhcFu+32/WvFtXjFTSVtPX0La6OsppBNC99PIRqHe/TmCOoJXobIvE+l4gYfI9kxgr2tDZ6OUEOieBcC3Y2NiufrtLiXyx7HluoUbJucVwzT4
k0rarCJaRgDxVyRRMZu51y8G31ApcnZAxanxAVrIJXMjPWM7/Aqs+J2cvbM0jDmMrXUuHizvBjcbzEdXN/ZabW9SoaLHpAQQMYY297Mjmt963NPTKNWH5On0
uj4qm33Z6ikhxNuzsMnv3Edgk9mxcDyYe5t/8Y8BeW6rNUl95cZYfWKc/itZmbTETeuxOO/eKcfirfTP2dnJ6vbS4yW2fTQN9HPP4BaNdgeI4g10cvsYadhd
rnkLzCc5kiwxavaPUTBbIzay1jilU02vdz5BZWWncecgvd3C+qrCWy1UTt7AhjuS5E5Zj9qqPY54H0ULgwVns2oyv3DhGDzaCLajtcG1+argZvY0EHFpHtPM
OmkCmck5rrpMVZR0WJGWiZTv1U5OrSBYNDDa4Fzy3VpxsUG0zkdSlZXU5VM6TEMzDKlHVNrqaOtYW2ppmx+EWyG2lr2jax33HK1iN1D4RhVLm3+m12LRyuaS
1pBu5vcW+h7uakcWjYJhBPI8Ovrlkb5mt25fDr6rhs4vgy9XUtU6obFHLeCeVgJEjQ0uaSBvcEW+Kij78LycTR9RnOSrtWSyOGuWqCprqzEx+sp2yPhhe4jW
ImEtsPVzg74WVhQYZFiYnlbT07JomjwzoBI81rEnntZeN6vMFVTsfDgmL1cVO95nEcEjms8TnttexPS69k8PMWhxnAYayMAx1VF4rCdiDYOI94cCPeFqa+uy
j+o5ZTNTWUzhY5Tfc2oqmlrI3xVMLIalpBEsYs3bbdq4PLVRVZNzfiWW6atjpsOqmuxGiY5mtjXFwErAdrC5DviVA8f8QdJQ0WGUbx7TUyCoeNWkiOP3cgXG
3wVTUU1ZTAYnSVNQ6aja4Swvlc50TT87TcncWFx1AU6HTuUXY3wzd6bCcJK3wz0fjeJ45DTyls9HUsINw5rmn77LyZx/xR1ZmOhpnxxxvggLnBhvu535NH1r
rcwcQsToaUPqsdaxpBLWtmDnkegVHY5i02OYpPW1DzJJIfnONzYcl63puldc/kZ2Nfctmxd2aKEIXozgAhCEAIQhACEIQBqLPM0kOG4I6L1NlXLcuJ5YoJ2Q
NLnRxAvawAkuC8sP+Y73Fe/uE1FBJw8wgllyfZ7/AOiFwurT+OuL/c7PTeZSX7HAvyc+lbJe50EkC3L3LJRZfZS0DHSRtsWB+p42HU/irgxCnazDa6QxMBdE
4Ntz32/FV/xYroIqSjy9DMIpnwGWtk1W9npwLON+jnbtHxPRechdKbwdmzEE5FVYzVQRYX7Q/wAjKqc1n+ZYNLPr2PxTsCwA1dD7RHgntk83nMszGsZc35at
yALbgeqjqSFuaM44bTPh/oTm+MYHbAQR2EbXdrk6iPcFeWEQUmprHU/t0jvK0DU0X6AW3KyW2Opcd2eS1nUrKJbK+5XWTsty1eadVThUOFw0kRfqIaOeznam
7ctgf3l3L/YXxGOOsYyS/ncIHWt0a09vW266fF3w4TJFhraWnFOWA1kULbte872vcnyjrfncqGxHLPgSgwOjlhkHiRPuAXNJ2uCdj0PqtOWo3cs83dbO+W+f
c43MOVKLFmslE0QrmPDoapjC17HDlsRuPQ7J+UqhmOUUrpIY21VNM6nnEIvHrHMtPUHn6cuix5ip66bG6PBi91BT1TXF1QzZ7y3nG3sdO9+wKtTK+QoMKwqk
gpmMp4GsBDGjYX/73v1usdt6jDl9z13Q67MObf2nJuw94iDWtcATYWFltfydDWBzL6huRfcWVlsy3TSU4ic2wDtQ96zVWVYiweD5HjqfuXOjfnnJ6G+vfLg4
eny1NUQxyOY7zNBt6LZblN7RfQ/3XN1YVDhwihjEjRqAsSFsihGmwHwWB3zzwzaXCwU/jeUXNbs0uY65JHzb9j6LkMuT13DXFAyUGXLkrhYk39ie52xv/iyd
v3Sey9CVWDtnjd4jWltiCFyeI5PhmbJDLGHRStLHs6OaeYXQq1CnHbM5+q00NTDayqacuzfnfEsYY0yUtM51FRHTe5veV497rD+yrFocoOexjppw0kbsG6ls
s5NgwpsNPSQNipoW2ja0bC3RdbS4YIbavnntyWO7UNfbB8GTS0R09agvBx7cpRloDZXO77LHLkrU5pL3GPq226sJmExyEEblbsOGRTBrr3IOki3ILSVtj8m0
5JFOYjkSRz2GneSL3II5Fb1Lknw2hzyS93MgK2mZeha5uoXaPmtH491uy4O06XljSOWlbKlbjlkfLEqVmTXOAa2TwwOWrktDGspVFBg8zo5GOPiMeHvYTosd
ifS9r+iuV2EMaLCMW9ywHCHMDwQHNduGg2VN1me5hskrYuD8nnWelZiOZsIijhfTSCSWnmp52/rIwYy8A926mktI2K64ZDZbzNj92gbeisx+R6SoxGkrn07J
KmkDmwykbsBFiFvNwlwHIN8trW5KzsswlFmDS1rTwcc5KkkyHEAWmOBxPQRj8lpv4fUzg5rqKlcP3oWn8FbjcIDNyAXE3JHRDcNaGFukG56qPktXk296KSqu
FWEyuAfhNES7qIQtdvBnBpRq/RFHYf8AVBXm3BIw8AsaCeSzR4NHGQ/wxYFWV1y7MbkUMODGCsNxg9H8YgVmHCPB4GhwwiiF/wDqGq9jgcM4DAPDdbdar8Ds
PDsCB1KfNd7G6JTsPC7DWDy4fQN90DfyWdvDmkBs2jpL9LQNP4K34sLYyMOLG+JyskOGjWwts023sq/Lb7I3RKndkCOFgJpYB6CID7LLZhycYxY08bXdBoCt
KSjLXknSXeqxtoAXl5F3Hqny2exuRXUWWZo3ABjRflst+PLU9/NI1n9ld0MNGvSACBvus0eHMc65a0+qjfY/I3I4U5Ymvczkj0asgyq54H613xXdR4a0lwIb
ulbQar6QGeoTM/ZG9HCHKlmO1PcLdUjcoNOxksFYAoLaBZpHUkIGHgHdRmz2RvRwDcpAE+Z3wC2WZTjfE7U93u0hdocOAJIA+KzU9Bq3t9SvF2eyHJFey5Na
4EXBv+0wLWkyMx30IXe+Fp/BWUcLsbD5w7prMNJLibG3ZZN9nsbkVjJw6gltrpqZ/wDFA38lhm4W07gXPoqJ/oYGfkrZioi4+ZoDfTmVkdhoG9lb5LF5G5FK
O4V0ILv+aqB1+1Mz8lgdwloJBvhFDb/IMH4K7JMPBsLJ8WGtYL6AXeqK2x+Srkiizwlw4A3wimA9Kdl/uWtJwcwV+78FpyfWBqv92G23sFjdQD0+Kt89i8jc
jz5JwUwF53wWEe6O33J/8yeBEEHBYAO4afzV/ihaByb9Sx/o5rHDa/oo+ez2TlFEQcDMEaSRgVPY9XMut2Pgrg7OWCUfxjartdRtIAtZNFBvyHxUfPZ7GUVF
Dwlw5gs3CqFv+YYfwW3Fw0giI00dI23LTC0fgrS/RwHmcLOHQcllbRghHbZ7G5FbxZH8MjSyJhH7DAPwW63J5AsJ7+gAXcjDi6QWNrJG4dZt/mt7LG5z9jcj
hzlkggeO8WSnLTWNcfGfqHVdv7CDysT6rB7GdZJAv6Km+fstuRxTMtEixkeQsVRllrWktnJPZwXbmgDjbQ1t+qZPhnmvqJCpKdnstGSK9myzKXi0lgeiczKc
xH9abrvWYXdzSGgD1W23C/D8w2I6qIysLOxIrsZUmb/hOfpdBypKdzJ9llYzsLa8XtvbcprMMYzm3n1WTdNeSm9FZvypOTdzk4ZLlIvqbuerQrMbhoA8zRb3
LDNRtIsBpAPLuquyxeQpJlaTZIe1ty1jh7go+pyK17TqpIXe9jT+CtpuHiRpc0NsOd1gOFBoa1oub23UfNZ7Jyin5OHVK4C+GQOv2gb+S05uGlBcg4TS/Gnb
+Su1uFEg+VqQ4XoLS5rSB0Vlfb7GUUY7h1hbRvhdMB/7O38kw8OcGd87DKY/5hqu5+FNDreG2/NY3YaxzR+rZ8Qp+os8slNFHy8LsCk3OEUx9RGAtc8I8vW2
wuIe64/FXo/CWgf1bER4BA9heGt1dQp+qsXktwyiWcJcABNsKid77n8VmHCrAIdzg8J97Lq7v0HG0/Mbus0OXo5DYxtCr9VZ7JTSKS/mwwkMJjwmmb6mBqxs
4bULXG2HU490DfyV7SZWYz5xaR2Q/K7QzyNZ6q31NnsrviUxTZDpo2jTQUw/zLfyUlDk4BhcylgaB0bE0fgrK/QekkOs1gFuW5WIYU4HfTssf1Ey2UV9/JaT
TqZBGGj0AWu7AJQfK0W7hdvj1bQZcoDV4lVRUlPq0AuJJkceTGtG73Ho0AkrSw3As25iYyXDcAiwmhedTKnH5jHI4dxBGC4D+ItPoskZWz5XYvlI5ZuX6gb6
g70us7MAlLXXkb7iu6/mwzXFE+VmJ5fnLRvEaeojaPc7UfuXNYjitZleVv8AKTB3YZR/NOKUsoqqMeryAHx+9zbeqlxuXYbkzjcdy49hDybk9brmKrKUkdbB
iVLKaTEId2VMQGoAdD+030KvCfCRiELZGOZLE4Bw0nUHA7ggjY7KKnyw527W6gOwVoXyXEis4wmsSRUNDgdZM+aomkHjz1D5ZfDGlpc49Be9l2uH5dqWQMLt
9upK7CiyoHyNbpNnfO9Auh/RDdUY+gwWuq2amXgKMYrCK4OXKgMDi+57klY35dmsN73/AGVZAwhgje4nSGgkk7WA6/BROCiqzTLIzLmHvxeIEtOISyCCjJ9H
kEv/ALDSNuaxRstn2MnHk4h+V5PDJH2pHZcLdnM89uVtj7laUvDjNEMZlfW5bi0t/qXCocfr2v8AALnMYosZyxF4uN4CJaNuzqvBpTUtaCL3dEQ2QC3bUs+L
0u4zFnDz5aM0AHhR3vzLB+Sr7G4P5P5lw+aQRRwSslgLyNLQ6wc255c2FegcOkw/MOGx1WG1UFVTSXLZojdrv/ydQdwuRz/w/ixujp2zwMnZDMJRG8bXANiR
13PJXp1DUtlhp6uj56nD2U3jeOuxuCSiwRhMUrSJcSlBDbnY+GD887nfkPVaFLkU0mHF5fUSxwx6I/aJC4NHoPxVu4bkBs0mt0dmNGxIUniOX4mUktK6MCIM
5LfWohW1Gs0tN0+uiPbk8x5ZoLYI2w7j1/rFdHDzMzcoYlLhddeLDauRxp5XiwppXA6mG/JrzuOxuOq4DJlGzwvA03tWuj+HjK1s2ZXa7HKynMLZIZbjQ4XD
mu5rZ1Djb9s+xmv00dRXtZVdNU1GdK3E8afdzZ3Ojpw8WLYW7Cw9Tc/FasmFyYM2nxIbQPPhVLC2/lvs/wCHI+iufKeTqaCnqmyUwbHAGxRtAs0ADcBGcsu0
dNltmina1zo9LgBs4aTsUjYo4jHsZIadQrVfo8RZ4o6igzJV09QSWsP6kkADwzu21lAq2eKmDxVmDNqY23rsLlEE+ixvA4XY4+7l9aqyGjnqIp5YoZJIoGh0
r2NJbGL2u49N17bT2KdSZ5e6LhNpmFC2cNwysxirZS0FLNW1LyGtip2F7iemwTKyjnw+qlpqqF9PURO0yRSN0uaexHRbGVnBhMKEIUgEIWako56+pjp6aGSo
qJTpZFEwuc49gBuUBhRYkE22HP0V3ZT+SHnvMVHBW1sVPgdJKSCat2qRm2xLByudueyufLnyacPyRw6xihxKoFdWYkx0VTM1mkCwJaGDpbnz5m65N3U9NTwp
ZfpGKdsYnil/zHe4r6D8LGD+bzBWg6S72cX/ALIXz6nZ4ZlZe+kubc9bXC9xYDm5uVOGWWXxw+3YlUOjbS0LXaXTENFyT0aNiT0HqVqdZTlXBL2d3prUZSb9
HVcRs1fycpKWgpKdtfjNbJ+opXOs0Bu5fJ2YDa/fkqnx3LE1XDUvxTFmxxSv9qr62S2uql7EEgNjbtZvuCXFs0yYViU1RWv/AEpmbEBZzYRYNA5RsB+bG2/M
9d+ZTcFwWvzJjAkqom19Qxge0H+ogJuNr7E/vG59y89GDgs9joyzc/2OAMjcAzhQYjDJVvpN431NVHo8SN212t7A23PZX7gk7oaZ1TF5Xloaw+pBufq+9V/x
mys7DJcIp53iV0mGnW63XxHX+pQlFxXqsHy3htH+i5ZK1zBGJHvDWXGxdzJtyPLqsl0HdFOJ5nqeim5qcF3Lec9k1cYjIBIWh2gnzEAc/rXRiOGpp6Wgla2M
MYHMktuHO3cCOoN/uVIYVSY0/EjjLpGzYmPL4bnaYSz/ABY7G4vqPXnsrOwTPWGYsY4qmb2DEWgMfTVf6t9wLXF9iPUXC5GopnDlcnKt0VumS3ruGecAc7LF
bUwv1z0I9rhcBZ7JGG+4PTYtPoVa+DwGqoKWdou2SGN4t0BaCuXzK5lTk/F53EPkbRS+IR9Nug2d+B+BXc5OpiMq4OHbkUcIv/m2rnuWYYfs9D0STSml2FZS
PY+4aASLrN4RLgDs7qOykhSmR1vNcbeVPbTta1oIu49VjwemyafgajcD4JzYCDvsey3mwMDXHVe3Qc1qzPa67G3sLc+fNQ1yR3MBha1p29Vhkom+IySb+qt5
W9SpSClkLgHsDtXLsthuEMJc5z9ZA27BWim+xDeCGhpnueS06QfmtAQ2JwbY7nuFOw4cwEGzie4KzyULXhrWNDR9IDqpcGyN5D08E7y3RZgP0z+Sm6GnaGEc
3XvysslPEyN+7RyW1ExkhGlpLh2WauCTyY5yyhkcZJc7wxYGwF0/wmljXAEOPNvZPDmxRNBDtQduStqHw5XMBFrraTTNd8Gm2BknlLi0rDLD4bx1PK1lMGhH
iEM590stKb/tDuAp2EKXoh9el2nYH70SNJDnWAt05refRM1Fxab9010I0WIsO45pjgZwQzoNTBZu5TBTgG4BLhyPZSrIm7AG/YJrabzuP1qriXyRfs51gkX/
AHh0WVlNqJvcgdVIvhDgQANJ6J8dPpaGkeXsowNxFyx+R2lpvt81Ym0xklNyR6kKZ9jIkdbla6c6hIaCNtlGMjJFmnY67ALlNOHtPJv2qXjpriNpHmHVP9kv
fVvY7JjJG4gX0NiBbmhtG5v0RtzsVOiiaSy5+CG0IbqJG7iq7SdxCinLnGw03WwylDOTduykvZQDyT/Zb7qyQyRfstiLt2tfmlMG+3LspUUIJ5dbc0vsYHRT
gruIoU/l5JTT3dyUuKUdkns1jchTgjdgihS36LNBTeGCNOq/bmpMUR591lbT6RYjdXSKuRFmnGou0801tEXOJDdlLOpr7AJRGDYW5KWhuI5tCAeVvRLJSgR3
tzUsynBANlikgJAA+CjBG4iHUJNiRYdFkZTANGykBA3tv70vggdE2k7iPNOLXssb6UD6PNSjYwRySOhvazbqdoyRDqUBp8vuWP2Swta57qZdTnY2tbkmGA6W
nuocSdxD+xm/K6X2M36BTIpibJTSXO4H1Km1DfyRBpbnknR0LXPAdsD1UsaUX5JRSEi/QKdrJ3ESaO2zQR6pppbADY2Uw+Pa42SOpRa9gjiRuIUUrdW7brG+
jDXEAC3qVOCkF+Sc+hBFwFXaW3HOml8w8qyGjubFvJTnsjQL3uQkMAdck2UbRuIVtCLt9U8U/I2uD9ilfZgbHVuk8AW0AbdlKRKkRjqctN2jYD600QankkbH
mFKtiLSGkEs9E3w2ndvL1UsZIs0+nVsTb1WvLSeZpIs29yp58LSSBsSsUlNa1xb0WNxJ3kOKJuo9ik9iu8W73UqKYN2A3PJL7Lqd2VdpO8io6cDVfnzsldTN
u0kXDuikjTankg3B2RJThrRtuFKRG4gXRgSOJb0smOpwA2zbqUlpRc3HPnZYnNA2Ywm30j1RxyXUiIngLn2AsLX9yxGGzhcH33Uz4Rc1xta/RYjTB7TcXVXB
F1Iim05MtgLeq3IW7WtYjqtgQ2JPUJWQnxAenVY1EncZZKXxYww+a3Nzeqz+xFrRtsR2WzSxs2seZ5BSZY1jbkbDZZVBGFyOZmoAX2ty536qDzPWUWUcAxDG
q92mipIzI8t3cTyDQOpJsAOpIVieDE1rnOA+pUnx0xRkuZ8nYAW6qV1TJi1Szo9kAGhp7jxHtNv3VmhQpSy/BaM23tQZKy7PR1H8sM0xtkzLUNDoKM+ZmEwk
eWKLp4pv55Od7gWAXTVGP1eIVPgseIA3zeFG7ex2Grrbn6bLlXY6amQyVcrYaeFgfI6V+loHMknp8VRWYY2VmeMfq4sfNXqcL4lQzeC0QltzBqabaWiwNjbr
zJWeK+V8cI6NdeeGW1hvG7Cscx+PBKL9ICacP8GpkiLIpS29w03vyBINrGy67C8ekkfKyUtq4dNnBxAsfU/eF57rsvtbglJUNo8UoaVgaaev8N0TGahpaQ8H
U0G9ruAvcd1rcI6huUs01zJcZhoKeZrWex1LjaqkIIDmk7BwIG53N7LJKpY3R8GaUElwXAZY+HON0j4HeDlOumEU1M8bYbM91muZblE92zm8mkgiwJCtZuCs
vycR6dPRVVxCphiOAzU0x8tXGYZdrEEggH4X+wLv+DOPzZw4c4FiFT56sUwhqHXuTLGfDeT7y0n4rStipx3rualn2rLJd1A2MWiaAet0yKg85DgDtew3U57G
3U4kXXKcUcXkyjkHGK2Dy1piMFObf4SQiNhHuLgfgsEK3IwqWWkjkqtkefcVrY5XD+SOGSGCVrHWbiVQz57D/wBTHyI+m645DeUxLN1TIxtNR/0ShZZsccPl
sOQ5cgALW5LmaCtiw/J1JgtK0Ngow2AuG2uzhcnuSbk+9FA4yzEfRBBI+JWy8R+1G6oY7m9WVUrw4ue4nS47k9lE4hxejyvj+FZfqBPVGtLGvkbIC2l8R2iO
45uJN9hyAuofN/FDLmVaqppK+skZUxROvFFC993uALI9QBAe4cgT1Cr7hlhVVmzM1dnfFWamMlf7Mx24dPbSXNP7MTfI311HotiFWIuc+ETx2LPzJhTst17s
zYGwmYOb+kcOisI66L6T9I2EzRuHD53I813GHx0+PYVDXU0ompqiMSxy3+e07g2/DouRxGvMFS9wcXRujbrHTlsfuTeCWJlzcw4O4gDD6zxYB+zHK3VYdgHa
vrWlZH5IbvKKzWFk6qooCLkWa30K5vMlKBRufc6hbcHn6LuatjWtOwsuTzKy9DKNgQsFc3uRRcnmXIAMuLaCdhibx/8APK9C4hIZsfaLAgBoHp5j+S875Pqo
cLxqeWomjp4GYpL55XAD+vPMnkFftFidLilcKmjqIaqIyNAlp5BIwkNJO4678l3r+6ZhjKOduSUqZPDoq9wG5eQPfYBReYqYVjqancSAWSOI9Ay34rcNSJsO
jPSSbUfW7yfwCwVsonxOvt/5vRtb8Xm/3NWtHhZMpQX83skpx7H6lpkwuPEqbL9dA4+XTPA+SJ3+nGRf94Lc4W5MwrKeXsUiZG2ermq3QSmUXLhe7G+7SftK
ufLOHw4h8nb5QsjmNdJTVuE1UZ52fGWOBH2j4rzdmDPtBlrOVTR1E2hk7WFzgTZhF+Y9RYL0d1dtlMYV55Wf/h4/X5nvx3TLyy3RYJl2gnhw+npKQua4zGJg
8rb6nNBHre5+AXiHO+LMx3OONYhE0MjqKuR7Q12oWvYEH1tf4q/c2ZrwusyXV0rcwRUJqmFkc7BsCNiAQb+my8zrY6RRKG+yecvjk5enTw2wQhC9IbYL1r8i
XGsrQwV9FIympM2CQubUSsDnzwbFtieWk3G3cei8lLZw3EqrB6+CtoqiSlq4HB8c0Zs5pWnrNP8AVUyqzjJWS3LB9XZKr2i7faKeRobeXUwt8t+fILzx8q7i
7FlrAIMLw6GZlXWxujiksdLANi8uPM+n5KHwr5SOCRZCweTGcXh/S08AkqoaZpc/xWjYEC9vceq868Z+IkPEnNjcRpGVEVJFCImRznrckuDb7X2+peL6b0qx
alSuj9sf94NOEXKWJLg4aCnkrJ2QRMfLLK4Maxgu5xPb1Xp101RljDKNg01eOSwNp4gXeSCNo+YP2QObj1KrjhFlanw6gmzZiWnRCHeytP0SObz9wVrZNy/U
ZnqxiEzdRmLNRHJjCfKwe69/UrtdSvjOSgu0f+z02hpcsv2b3DTIgxOulq63VUud5p53izpTfkOzQeQV04DhdOcXq42RNZFAyGNrWiwJ5n70uEYTBhbpoYRp
jY5kQFugBJ+1bOBDU6tnabF1Sd7cwBZeYttc3+x3lFQTSK5+UMyN+I4fGwDyYe+5/tuVM4LhMWL1+H+GzX4nh3J5COOznuHvdpb6gLuuPGOPqczMoGSBshpY
4nv/AMUzdz3k9OYA9SpXgtk9uMUz8VlZ4dO8NZE0j5sTfmge83J+C293xVbmarxbNQXZdyToMDkZG24tcX5KSflanxGLTVU0VUwdJmB2n3dveFaDsGp3QtIi
bYbbDkiPLQks6NzSP2SbLmfVp9zNZWpd1wcRh3DSWpoKilwnFajDjPE5hhmJnp3Agixa7dvvafgrowPD3UOD0NLM9rpIoGRPc3kXBoBIPXktDAMOfSkue1pA
Fl0DYNYBBuBvYrStlufBghTCrLisZGeE2KRoYb2css0Zl3MbXHueaxNtJUAMO3O5FhfspCKMltydJWNIyN4MDKRkjReHS4DmDf61rw0FpC5wtcrfkkmjdZgF
upss8TxM0B7du6ypRfcpl90YoqYCwa8OCzOpgXBztnN6ApXNGoFjdPuOya2IuB1FxcOWlZOF4KcjQA1hcdIA57KRhg8KDxY/MX8y4bhRMjZAS17SR2XSUd54
dRGwFrK9ayys3hEU+O7vmjUe3VPbA2AANN7m5uVIOpdEmonfpstd1owWuaNQ9Oas4pFcmGogAF9IJAtqCwRjwydjvbktoEud5trcwtiGMBnK1/sTGXwM4MtP
N+rBbueoGye2YSMaC2zgEymaWkg83clnYxpGxBPYFZlkxPAunxGEX2WrNSgN8o2Ui2O7TbmkawtPmIA7WV2k0RkhTStDgOqyezDxQRyW7PDqAc21ibAojgIN
iefZYcF9xpezkONhtdOjprbnkt5sQJsTYd06GNpad973tZSolcmo6JrmWde5TxT7B2xd6LdEIPTknGO+1rK+0jJFeygSlw+CeWahYXuFuaSHCw37rL4eobhV
2ltxpCJhe0lt7cylETb3Dbeq2hEAdk5kILd9j2VlEjcaJhOq/RZGQB262XxcrJ8UXqiiRk1W0+pwFk59Jdrm232W5YusOW1057b2ICybEV3M0GUwLQsjKawW
0Ggnlb0Sxi1xyIUqCDbNZsV2m3UpWwkC1lslgDiQOayBgtc7BTsRXJoyRFtgRueSwmIh1iFvSsAaLm5CYWAu1E2Cq4hMxxxuPI2HZN06mm26zRHUCeVkhZd2
wsOybScmqxpHlPNOkiuFtNja5wBFk2Vt3bDb7k2jJoiJwdu6/osgaW9OayOjLtVuYNkrQQQLX/BVSJ3GNkXiSEO22WR1PpcQNx1WyIxe42NrJruZ9VdRK5MI
hBBukbDp2WUXBAWRrd02E5NV8B52KGw3Iv0Wy1pPf60hGwN+abQmanhWOnqgxbWIstkNANyQkc3zjcke9UcScmLw2sA23I59kgivzOv0WZ4sAbJwbpPJNpGT
XfF77+q13MIduFvlup1gN0xzC24I5qu0vk1fBKayMAc3fFZw3TsluRsRdRhIZNR7QTsmNZpcSBcrb8O5TmMN7Xt8FRpNk5NeJmvleyR8JNiL+8rOWaNxt6JG
sJba+6nHsZNfSWh1zqJ6rC6IXuL29FulltiN1jLbDkowTk1TFcGywOiAO+ykS3bkmGEuFrKME5I00l723Kwz0xaAbbWUqI9+ixywhzbdyowXyRAp+pCXwL2D
nEg91Jez3+5YhA5xaANwsbRbJpCFwaGjYJ8VPpNufv5Ld8At5jdOZEAbm4PZV2k5Fo6ZsXPn2W0bbWYT7kjItJ5hbAbptY2uFsRikYmzCGF2qzbE8gV5q+UD
P+iuJuBVcjnPjOFVEbQDyImY4j4ghenw0Fo337rz18rPLEj8Eocfp2Oc/CpXSSlrTfwHt0yW93lPwW7TBSbRamxQsW4hK+mOaMpYhh1PNHFLX0fhskluWt1c
r2/BUxWYDPgVRieAyvp3VVOGaXRH9VLcB7Sb8g61iPUrrOGWcxVRsw6SUGpp/PAOksXMAd7fdZY3cH5q7N1ZUxY5HR0NdIajU6LxKlr3HdljYFoP0r3tYW2u
q1/0pOMng7aOsq+I2G4rl/FqaOlqxX19I6n9gqKZzGxF4sXPeRp0t53aTewtz2ryoyrVZ3xKuw7D308fgwCSSWqkIs0u0ggNBubi/wCO6wUWD5odjEGF1FDW
UBbPpq69tLdkUTCQZGud5SDYWsT86y6vh7kmXL2O1WMYliTMSnbE5lOym1NL9XznSNtYWFrNva+99grSUa08MvGSSwddxCxRuGYDTtkkt5mNu43J9fja66j5
KDzU8M4n2Oh9VUyMNvomZxC8+cYc6TZpxCLDMNvKdXs8On/CTO8ot6Dlf3leu+CmT/5G8PMIw7TYxxBo7nufid1jUNlOZeTS1TSionaCnDiN9gd1UXyn3Gg4
dTVbW2ZBVU0rvc2Zhurk0lgJIsuM4x5UZnLh9jOGnd81O5jRfkTyPwO6xVYUlk58ZbZJnnzAcchfkyoqjqe2Cd8k2nd2keY2He103Ccdx7McLJcPghy7QzsD
xiFe5s0+gi4LIWnSDY83utvyKqvhpnCTLmKy4birvBiefAqGvH9XO0kXPpe4PoQVPyZYxjIGOtqKAPxPLhnLzQva+Y0gduCI2u87QdmjkL7jqtqVKjJ/6O4n
uWV5OoxPhBQPw6SXCK+pnxGbU+oOJzGeKte75xft5D6t26WKzcPqSqwvJNLT1LRFC3xHUcQkDzFTkjQ0kc+tutiFCVnEnEcQoKyka2KixCqlNDFQ3vU05+nM
8X2GklwHIbbm66anm8Wm8GCMtpYIo6dgbvZosB9gC17Jz24kTjwbGLVrHMr3vN2Mhdvf0WD5P9YazOeajE/VG2mpWf2vOefxC4jiVmOPCsOkw9kn9Jmd4k9j
/VxjcA+pP2BWR8mDKVRhWVKvEquNzKrE3e0OB5tZazB/ogH4ps2aeUpGC6W1YLRqGeZ2txeDtdcDmzGj+lYsCpHQQVdRC6fxakXaxgIB0N5yOHVuwHMlWFNH
cjURfqLqseLGCwV+X6qd1Q6jqKFpq6etjtrgkYLhw9/IjqDZcipLekzTuU3VLY8MjcqcMctYFLK+WkfV1Ez3SPrJw2V+pxLiQ0iwBJOzbLDnXLxyXWwZmw6A
OjEnhVbKIXFREdr6Wj57SQRtewI5KdySzEp8Cw52PyRQ4pJC100VPGbhx3AtewNrded12M0kFAHQUt3vbpdO95BcDfcDpYX+tUndZXa5N5PAQushZ8jfKK0o
M94PUPwzDHGroKh0rQwV9I+BsjgD81zhY3PIXutzxAazHHHa8gj37Mj/AOKycaaamn4d4uZoQ90LGTNLBqJ87Re37W55c1xOQcxnFsu1dPNMZ62NnjCoP/nE
Jbpa/wDi2s4d/euvp5q6G5I9doNa9TlTRI5bzQzC+APE+gLmmozDm3D8OYwHcxxwtnkPrZrd/wCILxXxHxZmM51xSpjA8PxPDaR107ffdW3mfMFRgOB49iLq
oupKiqkGHQ3t+tcxscko73DAAewK8/kkkkm5PMnqvfaNb8T8JY//AE5ep4m1+4ckIQuoagIQhACEIQAtrDKCTFcRp6SEapJnhg+K1VYPC3BXQxYtmWcsjpsN
pnmPxdg+Qiwselu/qsVs/jg5EpZeC8si5Wy/jPD7iK+rxGkZHlbLsrqLDpKlvjVFW6zRIG8y2MG/8Th2XZ8LdNJkLDZC0AvfDe3vC8OyVMstQ+oc93jvJcX3
81z6r1LkbiXX0eU8OoHZZq6hsIjcKiOZrBJptfyuHovO9S0zVUVHv5Oro9XXTJu14Xg9GYYTNJUPJaf6Q8fANAsudwriZlrC6J9NLVzVNQHPMnsVM+VjCXHY
uAtcbbKtMe4ofpzCf0LhzKzDampqXyV7JozHLFBYbAj9s+W46XWfCcGecMaSG0NIDpa15DAPQD8TZeb+LZzIprusKt7KeSr85Y+zNOO4pWAvjnq5iJIXtLXs
haNMbbHva5t3K9L8JqMU2VKOIANIiZ9yqDMeU6XE4rMhETmeeOcPDy13QkjoeytzhXmKHE6WSglaylxOlDTNTtPlcw7CRh6t6eh2Kvq5qVWImfpmuhe2pcSL
IaDHG0Otv0CkYo7kFoAHuUcTtZrbaut+alMPabtDeTeY7rzqSZ35G9SRlzwQQGnmtzxSxjhqDm36dEzw3MZqFhaxuEtLE2WR4cS4h3VWXBhNqmbqDS21tW1+
a23Ned2tJb3KZDEA7SxxZbp3UhSQgF1+q2IR4MEmYIInVAa69/Tstl9EdTfXmpGnjDbrO5jXtNmg257LYVfBgciKjoywXNrarbJ7IHR6iR5SfqW4WRsFzcjo
0cwm+1mRjgNLAOQPNNqQyzQqImyRuezzOHNSeESh0RY7Z/buo/xNJ8zrg8yFtMp26w+MuFt7XSLalkS5RJSsL2kObYfetX2eNxBde62hUCWIkgO2u7bcLXJZ
azSbLYkkzEsmpLBcjfb9rss8MRLXahe9t+6yBo5jcnmnti0PaQCb3vYIljknI0xahZuxT2wGJ12tHuQ2IGQkgj4LJG1rHOPXoshUbGDbW8WPUdkri1w87t+y
ZUyEgBu5TXtMkbBYl56BUyMDBG24AdffkssbdB+Kzw0bQQTqueYKzGnD9raQ3pfmrRi33IbNYsv7k+NjjuW29VsCBkQvob9ScyO97cwsigVyY2sIT/DWTw72
G/wSiIct7+qukiDWdDY3S6bjkT7lslpDwDzSm9hbdRtRGTWbGNVgNvVAiublbTBZ2/NYy48irKKIyYxGL7hGgNOwT7XKDbkpwSYwLtJ62TgLi17bXSx25X36
nulka2wN/MOQTBGTEHNe7ychzT7AuueaZosbnSPegTWIv2sqjI8pzb81gdNvbukE0YPmFypSyQOl3Nr2CY4DTa9weabJJrfYbDqEn0m37qGixkjAAtZPbbnq
ueyYSNbT0ulDwzyg7KUiMjxbS0233TSNjbkUzWd7H4d0a/KLC3opwMjms3Lm7DmUuht72TIZttJ3v0Q6Rjn6eXdRtIyZAACm6BqGyC4OHPdNE1wp2jI8BID5
k0yhxG6XUB1TaTkyahZMeQGe5DHbu9eSRzt02kCO0gcglGm1gEhcOVzf0THPPwUOJOR9tXPdOJNvm39VjEm2yUzM8MAi5VcEij5wKabkk9AkY7unMA0gX3Vc
FsmNwY43Bt6IHmG6c5ojkDtNz1TwG3cQ34qmxsZMezdyLhLo+l3TnN1yb/N7rPoaWAkooE5NRzQRyWEx6nC5tbktl7nEnT84LESH7lv6xRtRKE0et/VYiwgW
duVsxXDruO/dBaAT3CnYMms5oACYWdVuCz7DqkdHdoA7qu0ZNbwRa4Nz6BYXsDdiHXPK63WWH0bFKWh/zmg9rqNjZOTQDCG72v6JpALrAXHdSIpml3K3oFjk
onDZg+Kq62i241mRl8d+xISsFwntYxrNLtTXDnZMaGa7XO/dUwWyZooi8udtpHSyyPi1AaR05pGRi97XvzCc4FtgDcH7FlRjYxzS1uxv6qOzJgEOYsImpJo2
SB7HAhzbg3FrW9eSmGMs2/QJY42g/NLfULJBuLyisuT52cQuGeK8JscldTxTuwUPMlPVRX8SkN/mutvYdHcrc1uYdxqqqSCJtbBDXRtItNE7Q8+/ovdGaMk0
OZKZzJ4w4ne9t159zh8lDDauoknpaN0Ej7kvpXGK/vA2P1Lebqt/Ob1OrcFifJXFdxuwuSj0mmrXkA2jfK0j67/guJxjiviOIQSUlHF7FTzjSIoAXzPv0B5n
3AKz4PkrOZOA41r2noZQAPsVkZF+Thh2Bzid9JHE/q/m8/2juquNFfLZnetX9iK5+TrwZqsTx6LMGOwiMwX9npnC/g7bud++fqAuvYDY2xRNYxoa1os0DoFp
4Rg9NhVM2GBukNGnlZSEWmaRwOzvUc1oWXfLLjsaU5ym90hj49TQsTqVlRDNG7fxG2dfoFv+E2xAK15WmIXaLrG44WTEmePvlAcEaijxibH8HhElQ/8A6RTk
2bMByI7Ptt2I57hVbgHFCrwnTSTgVDYdvZ6ols0Nr+UO6Adj8F9CcTwekxqlfDURNe1w0kHqqKzv8mzD8ZnfI2ljlbfy7+do/iG4XQhdCyKjYbdOolVxjKPP
k3E/DJI5HyYfUxVL/IXsjYS5t+Wq+4T8V4zGnw6WLDaNtFcNvUVZHlsOYb+ZXd1PyVGMmvGa0AHdoluPrIuujy18mCgpZI3y0msj6dSTI4fXt9iyONEeWzZ+
rXhFL8NeHOI8S8ejrcRZKMJ8TxnvqARJWOve5B5M+/bovZOHYZDhWHtp4rMAaB5VlwLJNFluia2JlnN69/VZJyG3LNj3XI1eo+T7Y9jCm5vdIiamIPmc4EH0
sqv4wtd/I7GGtNtcbY/9J7W/irSnAbM7ffTZcTn7B5cbwmalikjic8tIdKzW27XB24uL8guZD86Mk05VySCixAYZRMDQJakNswEX8Md/f27KsOIvFGLLbajC
cHc2pxyohs7TuyiB5vee/PS3mTbouCzdj+P1eaMRwytxuomhp2xO0Uo9nbdwN/mm55dSpCmyH4zjDTQCCAHW4gW37k9SV2KdFGL32s8xp+lTk1K3sbeH5gzH
nWjp8KqqiCfDKZ8Us1ZIXCpmDbOaxwHl+dYkj6lyBxOopauKjoDomqpKylc9p3jgc/zO+B5etla8eGUeV8BqpI26RHCwuP7R8Pb7fvVH4tXCifTYXTHRXVV2
GpPNodd0hPuBPxsulVCDyoI68qYaZKNaxkqritmv9PZgdRUzfBwzDv6PTxNO22xJ7riV1VRw9x6urK2TD8Lqq6kjMj21ETCWOY09CeZ9OvRc1VUk9DO6Gohk
gmabGOVpa4fAr2tDrUFCDXB5+Ut0m2zEhCFslQQhCAEIQgBW1QYpJ/MJiPhGJhbKykexgFy3XzPqdVyfiqlVmZHphjXCrNuHMBdPC9lWANuQFt/7JWpqUtsW
/DX/AGXi8M1+CWUYsz5mlnqWxvp6FgkLZPm6jexPe1ivQ0WHtnmjgjiMz3bbuLGNA67dAFQXAfG6fDswVdNK7Q+qiHhuPLa+3v3XpfDJmx0FS1o1VEkB3PNr
S4Aj3kX+C8/1Ny+Xnt4PPaxyd2H2MFHLR4g+opY6GOEyReDT11iXtfe4dvezSfjuFoYTQy0tQ9sjzG5/lkDvNfvqB6LpMPwpk01NFazHSNuB6f8ABdFX4bU4
w/26KBhjdtLExgu1w6jqQRv9a4crYwXJhScuSusZnosvyvkqJhSRCxDnPsDft3UhkulrcwZkwzF8GpXwMppbvraq8TZYj89gbbU6/Pla4C0eMOEiHLEdaIhq
pqiKVhIub6xt9pVlcOSPYjYhx9R0WCc4/FvR6npGjja/mk+UzvGtdpjB7bW+j6KboiXi9wL9VBNm8wYwAgdSVJUgLQ4P5DkGrgJ8ntJpnRtF4iRuCbIY0xVc
jXC2qx0grLROZ4bWgfNKyUjdFaXu3BNt1nS7Gv8Asb8MBY+N3zjbcKSieS2xbueixU7f1nu5LO+O52P9rst6K4NRvJsMBaASPtT2yvL78h96xxMe1u/Luthj
QWgHfdZl6MZjEL73Fg881rOgd4pB0iQcwVvOjAu4mx73WCaJ0n6y2xIF+6iSJTMHhNdMGuI83bkFljbo+kD7k2SOzg5vzhyB5FZacNc1hI3I6KiXJI6ngc59
iTa3IHmmvpnxTC2xbzvyK3gQG3225LC95Y3Vp1D6ysu1JFMmKLexss7pS0XaN+wKwNkaweYWJ5BZWSNNtNh3uiZDMzZj4hFljllc14aBquL7dESOEfnsRfus
kDS6Rznt035A81fmXBXODVYHyXOmwvY3W1TxEWDCQRyQ2lc5+7jpB2C36aHwg59reitCp5IlJYGwse8eazVjOpkrfLce9bOggEphJPVZjGNGpouXavgljJAc
bc07a1rI2DewQljXA7WJHuSuc/QADb1KVxG1jdIXABSRkBKCSHMJA6hOYGuN2mybcC7j5T2T2ua7oieSBdJa4uJ2PVMcAd1kDw1YNXmd+yeSuShGm4HqlLN0
g5bX2QHkHcg+5VyBG2dy3Ca6w5bWKTX16rG9173dZMkDZSDck81ryVbWlQ2cc54NkfCX4ljeIwYfRt2D5nWc937LG83H0F1WzuLeY86NtkvJtTPSOF24rjkn
sdOR3ayxc7v0WevTW28xRpXaynT/AJ5FuNqRq1ar+iT2hpJubH1VIVOXOKOIEur88U2Fi/8AVYNh1wB/G/e65usyZmWSctreIeYpmX5CZkX2hb8enWeWciXX
KE8JM9Kve754tpd3cAmCsiYf1lRAy37U7B+K8uy8M8AqHF9biGKV0n0nVGKPN/g0hY28J8mSusMOdK4cy+sldf8A1lkXTX+owPrsOyieqW4jTSny1VMf4Z2H
8UOqWHlNCfdK3815+w/5NWDVcbJG5UqPDcLtf40jAR/pKRd8mHA4Yy6bL1UwDnbEpf8A+Ysn4d+4/Gl+ku32po/wsW//AFrfzSOro2+XxoRbvK3815+qOAuS
6dxEuGzRlvMOxKb/APmLQm4P5Ai50OoeuIyn/wDGJ+HP2V/HI/pPRj8Sji3M8LfUzN/NIMWpIwCaunAPedg/FefqPhHw6cQ12GU4aeZNbIf99TUHB/hgGi+G
Ujz+9WSH/eVfoMPuT+Nxfgud2P0Lf/PqT/4qP80gxqjc06a2kI9KmP8ANU/Pwo4XRNsMEw8nv4zz/vLGeD/Dc2Dcv4aDb6M7v7yl6Fex+NL0XGMXpSf+mUx9
1Qz81mZilM4f9Lg/98z81Sb+DvD0W0Zepif3JZPwctaq4O5G0/8Ak5CPdLL/AHlX6KPst+Mr9Jfja6FzTpnhI7iUJWTeITZ8ZH+UC88O4PZGAN8vAD0qJv76
jZ+EuSw53h4M+P8A7VOP99WWhX6h+NRXdHp9jXPOxafc4FMcHHYWPqCvLEvCnLFrxQVlN/kcQqG/76wM4U4VBtBW43S/5LFph+Kh6FfqJXW4fpPVpkDBYuH2
pGyse7SHt5c723+K8uRcOpY/NSZrzPTubyIxVxt8CN1mOX83Ue0HEbMLWg3AlMcv3hYn0+XiRmXWq/MWenjIB+aHSBunzc150pMZ4g4K1r4M4wY2Gb+Bi9A1
t/TWzce9StH8pf8AQ1RFBm/LlThLLWfiNE8VVMD3sBqH2+5a89DZHtybVXVaLOG8F9RyBx3NwszXAbfaufwLNGF5moIq7CK+nxGkkItNTyBzfcex9DYqZMt/
eufJOLwzrxkprKNq2rlukcLixb5uousbTaQBbD26uar3MmcGrK68RIFisUL7gaha62zEGjc3HZYTGA4F3zB9io485LKWTIWANvzWNpImdssx2aAjQb3PVCM4
G2JZbr3SFhA7rMGjSTbdOO23lt6q+Mgw2DrWAv2B5JHMGodE9rdLr2HqhwDj7lLArQB6nsmRzB5OkWtzunsjN9Q2TW7j8lXOCBpaHk3bdYZqYWBbzHTutgWB
5H4oIJs7sqPktlo0o5T1bb4rM2zkssAcbtPLohkLgL32VcYLNmVrfKR3Rpt1JHdDN91kaNA25LIihic61rOKUEXud9rblOkaHAbLERoF3bN7qMY5JMD2u1eh
5G3NNO5F7m3dZvE8Qub9JqaWbi6xNNlsieEHNfbb1SRG5sRe3fmVmaGtFi6x6pkDQXuIB09goUScieWO++m5vumbElzSXHoAlkN3W2PZAZ4NnHmrd0EHhNDQ
RsSbprvS49yyjdjUhaBv06qjRbJiF9uvda8khabaXEd1tFw8NxbsFqSyb2BNiO6xyLo0quJ0rfnbDuFDVMIja4ncjoeSmqhw2BcQN1D1Z1xPDTv3WjYbECBq
WBpcT5r/AAXN408sp5HOPkaNRNvmjquirpRTNdq3aRyXF5nrXNiJa4jtbbosUVlo2HLbFnm7GWCXiDjshIcPDiII3uNBI+9Xi+JjacuazQHUjJT2JLf+Koep
aafPmY4vmsDGuaB9G8d7fC6ufOWODK+TKmvd86nw1hF+rg3YfXZeimnJREZYimcHmQYznjG3YBgE0FPQ0MjDX19Q0vjMoaC2EC4uRsTvbkFx2O8A80TYzT1w
rqbEont8GTwLxljXOGtw3OokXGysTg/mrLFDlCghqK+D9J7zVUNY7wXeK4lzyQ6xO559RZdw7xccxSFzZP1WoOYWm7WtG9xbbotWWrsqntisI8NqtbbKxkDh
EmH4HRxU0FMZYoIxEyJ40xNaOQABud+9uSrDjvVZQp8uVTsXpqd+IvYfZaZh0y6uXlIuQNxvyCu/FstsqdGIeEfDmHiOc3bS6+4/HfuvEHH7BqzB+JNcKuZ8
7KhjZoC919MZ20j3EH61udJrjqdTlyxjn+TQpTnPllc9EIQvoh1AQhCAEIQgBdtwkzLDl/NAiqwHUFew00wdyF+R7enxXP5Wy3VZsxymwyjsJZju8i4Y3qSr
0oPk0VGGQvq6WWasro4HOY2enBiDrfO/d9CeRXM1mr09C+O6XLMUrIweGU1mHCp8jZ3kgbdvs87ZYXRn50ZN22Pu2Xo+PPtBTUEMlO41lVO0aKaEhz3kjr2H
v2UNTZco8+0rYMRjFFjtKCyEvaA5j+rT3aVMYJlWGCEOjpvAq4iYqpthqbIBextzB2IPULi6nUw1EY5XKNyvQQ1jTb7EnkbOU7MRfT406CnrHPvEGmzHtPJo
J6t5equjBa6N2oeYxOtqDDY+8eoVDYhl+WsZO6Wl8SLxdOlzetguayznHH8KzBNSYBXn2FgLjHVXkiAG2odRd2wt2JXEt0vzfdFmLV9Jdct1L4fguj5Q0kdL
kWdzjGA+ogBe36Q8QG/1Kc4cuDqCI381iSPiqV4qcSW5myacKxCm9hxSGWGU05N454w7cxu69djYhWXwIqnVuCTUj3ukdQvETXO5ujc0OjJ/s7f2VpW0yq03
3HW6MpVKUJrkuGF5DxsHNPTupWlc1sjLXHSx7KKhjbCzxHOAYBu5xAA+tSNBW0lVIDT1MFRYkWhla8/UCuQk3yehm0uPJPUpuGt1kWO7St57nb2HI6h6qHEw
lLHt5qYhjdJHGb6nWsTyWdmuyXpZ3Oa1zRdxG4UjTxFw3Lbfu7LSwxmmN7SQCOWyk2ixFtluV8rLNOffgySOII7JzS4sc0gAdLJgIedNwO908OBLbbgrZRhZ
kaP1RJ5WWtokcAQbRi5DPVbRbrjaOXotQSuiIYd73t6KJfuEZWxkgG1yd7nkFljgD923NvgsTKlwYBbcdAblOZUlzfK8EeistpPI4wOJDtZNuQKJYtAueXcL
EKiY3j2NuRsmtppKjnITvfmoeOyIWfI2Se7yA3b6JCyRQySTh2ny2tdbUEUbLgbv62FwtjU4DS0Wv6K0a88tlXL0Y46d92Bx0gH3rcFMxsbgTuo8ve9wjBLd
z5rrZiaWEAHxD36LZjhdkY2PkY1mnbVsskTNTQQ5zR2WPxXarFukd73WRpPK6vlEDHbuHZKTpHX4JC7UeyS6oSK11zt9qQCzSUNAAcb8uiRrQ3ooIHH5qxEm
2yUtOvd23uSF19rWUFkKDtuClFxvYWTTc7C5HvSud5QBzU5JHc3E/egvWItcetvRLoueaZIMnPdNeQPnN1Dsnxt2O/oiVoDeakg1JnFjRcbhVlxV4uw5EFLh
tBSfpbMuJEspMNjO7gOcshHzY2nmevILp+JGc6PIWU8TxyuLnQUkWoRjZ0rzsxjfVxIHxXnfIdPWQ1Fdm7M0gqc2YtpdN+xSxfQp4+zGC3vN7rpaPS/NLdLs
jg9V6gtHXtj+Znf5I4YQ1mMMzFm6oOaMzyEGMzi8FLfkyCI7NA6G1zzV+YZksPiZJXyvjBFhDC7Tp956n3Kl8oZ7p8FxFldVM8aLQ4eW3lJ2BCl8x8c5auF8
eHyx0kGmzpf8Jb/d94XqIqMVhI8VC+M18lryyU4oU1FhFRDTUUzg4s/WRa9WjtufeVSOZsVjiOkS6iOdisWOZ99sfJHHKXN6vO7j8VWmecwS0WC1U9KGuqbB
kLXcjI5wa0H01OF1inLnKOfN/JP7TrmYs1wBYL3NgTyWSLEJS64LWg8iO6tvBvkyZCjytQU2O4bLjOOS07TU4vPUysn8W3ndGWOAjAN7BosPVeepYqvJ+bcx
5Yq6ySu/Q9WIoKua3iTQPaHxl9ti4B1ietr9Vq1ahWSaibFtEqlnJ3UeLYgIx/zlVNAHzRO/80x+IOLT4lTO89tZP3rlHYx/1iR2LD6TrO7LM5yNHMvZ1Das
EHzuHvWCeoJ5PK5wYsB1R+lGn6SrvkOSbjmkb/hTdbTK2Rg/rnLl/wBIsI2l39yR2LNYN3k+5Vyy2ZHVuxh7NjI4+qb+m3NH9Ybrj5MYvyksPcsDsTJ+nZTu
ZZOR2TsckvfxHA9CEx2YagbipkDu5cVxhxA/tpjq8n6abmZE5HZ/yoqowbVU+nsXlYzm6pvvUyj+1dca6sJHz1iNZbm9Spsybmdu/NtS6MgTOcT1J3RDmqpu
LzyW964Y1xvs42TxXFv0rq28nL8FiRZwqiQPFfYd7H8FutzhVBxF2PHUPaDdVsMR0gfrLFZI8VeDtJce5WUidzLDq83wU58R0DtPWNp5D0P4brXOI4bmKB7K
Wp0zEbQzANJ7js5cPU44Klga+zrcrCyhqlzQdUbi117gBW4zwSnyZDVYvkLHHYjluvkwavY/XJCy4p6ix+bIzlb3d+i9T8EeOFBxZopqeSnGGZjo2j2zDnP1
Wv8A4SIndzD9Y6ryZiOJOrKZ3tLz4jPmlxvce9QuEZnrcsY9Q41g04hxbD364ZOkrfpRP7tcNlg1GkjdHK7na0WunppJN5ifSeE3LT0tdbDAQTdcZw0z5R8S
Mn4bj1A60NVGXOiPOJ42ew+rXXH1Ls4yHNG68rJODaZ7qE98VJCuGtpb81o6d0jX76T8E9jdQuTb0WEDUdxsVifJlRk0hx9U7S4SOu5GzTzunEhxeb2CYJwM
kk8/l5HkE3xDdNkJBG3xQXeYbWuqskUai5xsbd0obcpjedtRKcH6HDqgHtIHuPNYnSG10jyQSnNbbmLox2HNeSLHkggNkB6DqkaLO9FkLUJAAA8901zXF2xs
iIkCxFz3T726KzSwBou3nv6pQzbZKfMOVk2+kd1UjIyVukaRuldewQ9t7G6a4m1kBiLQDcblI46gAnHZMc629lDLDXPMQ2G6I6gB1g3zDn6rK9oc0LXa2z3W
Fz2WKWU8ousGRzde4bbumhpLH25AWWQnyLCHEEjp1UN4IwEYPK26DJ0HNMF2nnf4IkGwIv63WMs+WDnkNWlNPY7bn1WeQk7clpzNLQdNgO5WORlijUqDK83L
gAOgCiax5J0EXaOik5piG2vqB7BRk9hchpsRyINytWaybEeCErQd7+YkbELjszxQ1FM1rxpFxYnqVwXFzNeNRZ5dR4fjNbh1PDQxyBlE9ttTpHtLnNIIcdhs
Vy44k47g8ns+YauLF8NBH/OUUAiliDvmukaNi3lcjdvUEK8dNPhpmp+IUK34Zdzl8fb4edczvtpIjjAA5n9Uux4uvkq6fAMEcB4dXFHUVDSN/DiaHWPoSWBV
5mHEmfyyzE977MaIRqbvq/Vi1u5O1h6rq8TxCszBX1uK1zRA5uHsggog4f0eG/l1H9txBLumwA5LuYcVFs3LZpQSRw2V4n49mDFHzNbLSwSCnEcjA5riBqds
QfQfBWvwozhS4HG3L9WRSz6nso5JTZksDjfQ09HNuRbsBZRfAnK7YqKSonb4j543VLrjk6Qk3+o2WtmTB4aemrKOrhZPGyQjS7lYEG47H1Ci+ELv6ZpX6KOp
q2vhl+RsfHTxsB/WHURfdp7sI7EBeHvlcsYzidAI26GmhadPPT5nbKIw35RWdMs4690WJuraOBxhZSVZ8RuhrjazvnX5bm/ILneLXEiXilmoYzJAaX+jsiEJ
sdJFy6xHMXJsTuur0zpV2i1Csm01g8nCqVc+exxSEIXrjbBCEIAQhCA7XgzhNRjvEvBKGnm8DxZSZXai0GNo1PHxAXtHMgosEdQ0k2I09Jh9gI2SvEbpn2ve
xO9th6BeJOG+fp+HGN1OK0tOKirdSPghDz5WPcW2c7uBY7BRuaM4YxnPEXVuL10tZNclgc7yRgm9mt5ALzuu6ZPXalTbxFL/AC2attTtfot3inxOdlzPdLS0
UTT7A21VK0gmTVvp25aR9qsmjzjTV1LQ5ip2lzWNa2tjt5pI+dyO7OfxIXkOqqJauR8s0jpZXDd7zcmwsLn3AL0jlxpwjD8Jr7XoqiGKGsYR5dwA1/4H4LHr
NJXRVBR7r/Z2enp1pxXgtDiPmClhweWjp5GRisc6qkqI3AeDTBou8Hu75rfUnsuc4bZFnxLD3Vr4RSmciV239W21mMH8LbBaeN5fo8OpoKYSyTwVdbTx2kPz
Ide0Y/cG+3qr6yhRQw4ZSt0hpkjdt636Lhzn8cPtO/BOT3M858b8u09BiOIQsAPs9JAXPO5BO5P2ro+GGaX5IfPJJQzVUD8Opp5nNe1gia3WNR1EXuLWCfx5
wz23O+K4fD/WVZpIGMPfSC4/AbqNkip8QwvGap4AoH1VNQxuJsDBCQ29+xcXfUqzzZWoy7GO+TrW+Hc76tzW3iTXwOtPDgjWt8GkqAGeK/rI9oO4HJoPqVIZ
BwehPEcClgipDh9IZtohE6oc/wAu1vnNaL3PQkLjcqZmw6TFo6WlcdmkNdo0smA52cefw9FajqOOkqMAxOK8pjro4Q9osdEt2Pa7udx77ArltbPtSPKVam2z
VxnaWnRN8lugUzSO0tbd1rrRooSWMDToOlSNPENADgHb7krTSPYyZIwVbYpGgN1lSj5Xu0WsGkb2Kh4oGNdYN27jkpGmIuA422tutiDfY1pYN6A3NiAbrIxg
0gjpyWCENY39pMmmDCbXDRzHdbaaSMTXJtvdqG7+SwCZ0zmuPLcA2WoKhxFgzf3pYzqDiQW2FzYrG5ZJUcGzFI1hf+0OqykN5gAN7BNpae8Jkdcg/NB+9Z2Q
CMX+keYWSKZRsXw7knobLdjp2AA6RdYqazX3JstgsBt3K2oxRikzFCwtsBsE8ucwjbUneWKEBrbELCZAQS5tyOXor4USDI2Mai5pvfqnsAYwEbLWil85J2Ww
AGuJvz5KE8BjnAEbdeaVuw5bocdQFkNFwpKmNvz3DoE4aTfbfonhulp7pGm4JKJAxPaW3HdZGgBrT1Q7e1uvJNZY7hOxOAfuLdEliQnlt7prQ0E3PLmoHYSM
EMKRjAJAbc04kX+bZKSSNlGBka5xO/bmmEWKX5xaVjf5OW7UHcytdzHUpXXa12o3tyTIyHtv0WKreBA4DfZWRD4PPPyksyNxDN2UcsucHUrXS4vVNPJwjsyI
EdfMSfgubq6+WfDHVEUJMLL65Ol/+9lz/wAomt9m4u08jy7X+hmsaT28ZxK56HP85wgUNozAGkct73K9fpobaY4PmfV5OepefBvy5kZTlzJ9UjBv4bTbf3qO
rsdkJe0us13JgNwFytTigOsawSVGuxomRwJcB71my2ctRyjs48QB5krmM0Y/TzzUlEJ4nVAr6NzodY1Bvjx7kLSGLXv5nfWtnDaCLHuHeaGUNDHUZhy/jFNj
7SyMePNSObaRtwNTmtcy9t7W5bqk8pcmSqpqSZ9AMTxZjns0bACwHbcrxTxWxaGk42ZzMs8cQkfRhoe4AuPgDl3VyUHyhsmY1gceL/p6hoo/D1yQVUoZLGeZ
aW8yQeRbcFUjmDFmY/g+eM+VeHinizMIsCy6yriAmlYC0zVLQRcWYz5w72v35GmhKE22jYlJ2ZTNH21wNtSH4mL81zU2IAddvVYpcT3vfZdfZjuaah7Oo/Sf
qgYmb/OHxK5f9Ig23SivIPMWVXFk7TpjiJGw3SDEDve4+K512KFotzam/pTV80WUbGQoHR+3nusZr9ua5/2wu3PNKKmytsZbaT/tt+oHvTTWb/OaoT2zYXAP
xSe3WO2wTYycE77Zsd/rSGrDeo+ChRW2G/1JPbATsLKNuCSaFUCLpRVb81C+1i+4uUprd9ip2kE17XbqgV1jzUEa653KQVw7X9VZRwTyT3toSOrAGqD9usNi
mvriRa/NXwSbtVWNeHMf81zefZczUSPppCb/ADeVtlmrcQjisLkuO+yiKyvLYy79oLNDJnjF45PTfyHs5vix3NmW3n9Q9sWJwMvs1zj4clh0v5D8F7MgYGxj
qvn18i6aR/GCu0mzHYPJq/8AetsvoRSx3gZ7l5fqEErng950ublQsjgHO82mwWJrbt9SsuwBBPVYzHcgrl4OyhjmFgsTugPFgDyCJYwLlu7hzTxFZjQeijDJ
GPDvLvsmvY7Yg8uScWhuwPNADWAC1973UYAxlg4FOceVhdLK0RaXNNw5O8xeTbZQDAXkPJdy7LOx/iC7dgh4BH3g8imRRiMgNUE4MzGFxv2TnuAF27nssYku
bX94TiA0WAAHopwRgI9RaS5uk9kHcpG/rBc80ws0g90yDKdgmPdY7C/onD9ZueafEC0HumBgwFznWuLWTHar3vsOazVDQwXHNarZi8Wc3buofBZIc87WHmHd
IGXCQs0+bp3TY3eUWVWyUZfm7u3CZHEQbtsHdyguIcPXknOGlwuqp5IwI4dtj1WvIbOAbs7qt14Lna3bGy0i46zfYqJryXRhkJbuCPgnRPLiATceqQOD3eix
BgBJWF9y/cfJZxIaCD6rSki0tLTzPcrYkmDNtNxyutSTS6MucbE8limjIjmM3ZywrJVG6fEqkMe/yxU0TC+old0bHGN3E8viqex+fMWejJJjFdNl7DH7x4Nh
01pXN6ePKNy4j6Ldh3XZ8XMm1U+jMeBv9lx6kjDDKRqE0X+Lkb1bfqNxe4Vd4Xnk42yZhApq+nAZVUcrGl0R78vM02uHDYrE9yWYHF6nbdBfbxEg6zKGF4Dh
00+FwBrHWExJLngi9tRJJIXB44Y8RoqmMaR7O0bN5SR8nNP+kuvx3MMMUkjKuKF7fN5IhZ5vvvpIAA9VzVL7HiLax7IZqKMQOaZXyB7WFws3awJN7bLcoUo/
dM8nluW7PJUuCYtJFWT4jVB1S6N7YKWPm6Z0bdGr4Ac+m6s3LTaurqMRFcBFNidFHPFG3kGtLmBo91wfiq5xbCarKmKYdLO+OfDYwY2zRchqI8x778ztzV3Z
+gGE0OE4zBEGsowyOUs5eE/yk29HBp+C7Fri0seT3mllG6rMXnB1fB8NdluncGgEUkTHe8XBH1hY854U2sy3WzxM/WtmlJcB0vYrR4PYyxk2L4GfK5oNbBc7
GJztwD+68n4OC6XFmBmWMQJPNsx+ty503KMzsQalyfOfFBpxSsB5ieQf6xWqtzGhbGcQHapl/wBsrTX0iPZHjH3YIQhWIBCEIAQhCAEIQgAi4I7r2Tw4wGnz
XwnY50bv11BHpB5jex/NeNhzXtz5PNU2Lhlhzn/Mbhz3E9tJuuL1XiqLXs6vT/8Akkv2OPqBPU5cy5NI4uc2sg1X7h9lfxxukylgeG1+ISuZHZzGsY28sjzf
S1jObnH0+NlR80E8uT6GKlYHVPjNqGNk2aPMHb+gWeKtxnNOKGSml9qqyPCficzbx0zT/g4W8vgP7RXlpJWdzsbnFYSI3iHmKqq8TxrGZo2sxiojLmU4NxQQ
WAaCRzeQBc9+WwViZPygzFMpGjDIxH4bWiN+4KrjiJlpuT6HHqGIyzFjGPfNObve9zGlxJ+JV7cOIR+hm3Hms3f4LHqp/HUnEyVV/qORiyDHB/RaykidA0iz
JGjSO1iOXwXZ4Fw0ZPT0slFi1fRwR1Mc0lBK/wAaCQMcHDTq8zOQGxXZR07JYy17Gub2IUjQsbE1oaAALgALjvUSmuRPT1yeWuxOYdObtaTqNu1lK0hAIFg4
k3N+iiKRofa2zVM0rCyazuYG3qqx5Mczea7wxe7fcU51SXHzNPvWB7gN5G2CyBjmuAJ37nks2MMw+Dbpnk3DRe/cpSwvfI5217be5OgLW9LO6pI5C2pfZtmm
13c+iydu5Q2TExrAQQbpghB0ki4J3CRzwBb7ltRhphNgQfVZEs9ijeDaicHMa4jly9E54u26bAzTG1pS7tBBO56rbXYwjb2dtyC2IpdQItv3WAMAAAOod1kj
Gl2ytEhmVzANgPiteQ6QdtlsGRpPzrlM8Jxde/uRhGCON0jTq2t0WzA4PiFvNbr2To2frHA9rlKHtEjgBYIkRkHuLQABclOAcN7XSGQageyXYhWIHOfboset
sbdxcjklcd015swqSfA4v1uB7JnM3A+Cc5waL9UABpuHXPuVSAvYc+aaHAFw7pHnfZNbYu35oWHtkBPdKXfBY3SWOyDILIQOcd+Sw6yCni7vcsT76gAhI4eS
wb15+qWqaPAcA3pdOay1rrK5l2+/mrxRWR4z+WJhslBmPLOMABkLo5qGR/qSHsB+pyofDq0vqHRufckFrRfqvaPyksgnPGR66gi0sqi3xaZ7vozM3Zv2J29x
XgGnr6inmd40T4KmNxZLE8Wcx7TYgj3r1WimrK9q8HhOq6dqzd7OjqKpzHEX5dwtWWZxLiH2unl8GKxNkjk8Oc7ub3KjZnyRTGN49x7rdT8HBXo3IqhzdQ1b
JabEa7BsWpcVwrEZ8LxSnJbFVU3zjfmwt5PabbtIIKijV2cQs1Pi1TQVdJW0lQ+lrKOZs9PUMAJje03BsdvrWXGY9jIuOxfuB1uC5g4Z4/nfFOFuF4nmnCKm
KFrKejkihrS+367wrE+W93NAd7x0qDMWdsbzljz8SzFOZMSjZ4UVKYXQRUkPNscUR+Y31NyepKlJflH8T5JNTs4Svfvu6ipr/XoXH5gzdjOcMekxrHsSfimJ
PhjgMz42Msxl9Is0AdStWuqUZNyRlk01jJnlrC+4J36lI6p9fgop09jzWYSbrOYjcE7r31WSmYu5lamu6UPsoYN5tST1Sicn6VlHeJbqjxkwQSzZ3c73+KeJ
w4/OUN447lDag32O6jAJtsjT1SmUN2HJRTJHHqs7XOPMqMMjBue0Do4k+5NM24ubrBpcPX0WN9xzFuynBCRtGqDdrpDUn9paDpiNr/YjU61+fomC2EbhqSL7
pntlja6j5KgMO7vgmxz+I8Bp2KjBOEiZgkdKLk6W9SVkdNpaRDYg83HqsFNTF9gXgE9Od11GAZOlxMh0z/Y6c/Sc0ud8APxVJSSK8HI1dJJUua5tm2Ft+S5v
FajRUNhB1aB5rLvuKcGDYCKKkwmWonrS0+OH7tHKx9DudlW05MMZkkuXk3sBcuPQAfgtqt5WX2NiCb4PTfyFcHNRm3NOLPHkipIaOM/vOeZHD6mhe9aG4gZq
523Xmb5JfDuoyVkinbWRmPEKx7qypBFtLngWZ/ZaAPrXpiHUyNtzqdbkvI621TteD3nT6nVSkwDdAN23tyN1iJcXAA7FZQGub2tyKTdhvb3Fc+R0xYyBHu3n
6rCZHPBAFk8P3sUkjC026KoGCMn53wTiAAlIDQPVNc7ZVLIZIxziN9h9iytNgSdkNO1gjURZQSJq1JNVxsPiUkhIcbJWEXFkJRlZGHbuHJOIBJtsFjfUNGlv
UlDX2cQVZdir7gyHRy591kLLHnqHdKASdjul1BoA7KcECNZbqkF2uG6e1wJ3TbHmULDJLv8AKtLSQ4jst8m2/VazgDIVSSJQ/SNAvvZYhGI+bvsWUG4te3qk
sbizrqhIwt13sfceydGwnY7lOewgXCH2A52HdTjAMUkvnIG9/sWB7SDyuthwbqb5k6RjvonZRhtDOCOBGk+S7e91juHea1iee63JotbSW7Bab2mOw6XWGXHB
kXKGzASN0nle60ZQZAAQQR9Ky3SQXG606yoYy+9283b8lgkZImnIPFjdu3faxXmXjvk2PDc5ZdnpQaZ8rp5nGFxDi1rBdlwfmkuGxXpX2iJznAmx5XVK/KPY
6nmylXNHkbUT0xcP347t+1imqWHwa2tT+CRS1Tg8sj2l39HjLvLr3c/3Dm5YMWl9hpRQQsc1jAZZCCCS+3InqQPqus+K5ghwknXUNjmfuXSPu+/dvX4rja7M
gjbI5lNVPa/yNPhFrHE8gCbc10K4ysxweIhTOfaJr5lqo5MHqWkl2qNzQwkeYnYWHe69FS4F+kcumiqYRMZcPY17DycCOS8y5ZpJH4hiEs7WzVIlY0EDZh03
IHuuBf0XrrCnSRCOOosJWUcdw3e/NZ9R/Twke16ZpHpq8yfc8/4A6vyzizI2O1YthjzJTB+wqqY+VzD7wNJ7ENKtarxSHG8h+3Uj7wVAJAd85t5CCxw6OB2I
7hQnELLJxaj9voLU9dBPJJTyHla+7Xd2m1j77rhMvZtmpIKyF0bo6WSZrsSoXNJdSyt/wzR1BHzu4GrmDfG18mJHVT+KWPDPKOMm+MV571Ev+2Vpqw85ZAld
h1Rj1A3xojUyCRke/l1Gzm9/gol3CzMbMuvxd1BII2vDRThpMpaR86w6XsO+69xVqqZwUt2PH+TyM2oyabOSQlc1zHOa4Frmkgg9COaRbhAIQhACEIQAhCEA
DmvU/DrFZKThNg9BTuaJsQpZYHv6xQkjxH+m2w9XBeWF6AyTguJU+V8My8wSfpjEbF7STrp4L3AHY7n4kLk9SSdSz7Ohos73j0dnQsqM6VzqSgD6bC4AYXvj
O8xA+Yw+4bnpy5q7sqZbpsLwmARRMafABaxos1gPQKM4f5apMv0uHMhYIwYA0N/YANiB69z1XR4G9wwxu1yxj2m56tcRZeOtkuyPRwjtXJVHygYgybMchIOp
0Lb+umMW+1WhkYPZhegADzdVWHH9jppMcA5sq4B77aF3OVs0UdDlKnr6uYsbKQGhjS97nH6DWjcnnsFp6p5qRlzGPMngseI+a7jdSVNptdrdTuq4bDM8Qz1d
HA+gxCl9qlbDHJUQtDQ43IBs4kciu8ptbI7tsXOF9vyXISafJiVsLVmDyS2H6Yy42t6qUYTI2wNgoyie1zSed+hC3Yb6jud+i2YsxSXJJMGptybpxfqIa4kt
A2stWB5fG8Xsb2st2JheLE+X9q3JZkzC+DNFqc3e1hyWcQkaS4bDoOabA0E6W+b3oY14kIc429VfBTJnjY5nmAbc8781s0r3adwBflZa8LX6b8lswl7YwXNv
2WaK5McjchkLGOBFkxhFvRFODKx19k50bo2C7dz6rcXYwBydZOawudq6jkmtadN+ZHNOjcSNhc9kZIsbgC4htvVZT+sbbqsZaHC5Pm7osWOab3G+yhIoZXOF
wAlkjDjqPMJjTdxvt2KXWQdwsgxgGgu3Ox6pHP38u4SElz2gbA80uoaiLbd1UCPbd3ohzNTbBOIIbqtySar9d1XAHBrf2b+qQ/P25hKx21jzTHSO1HfmrgWa
5AumNaRbZLcv57WTXg6jZxA7Kr7lg2a256pWgOKaTqYDbyjqnNcDa3RSgDvK5p6DZNaSZSbc+Se86hb1umt7qSDK57RYOFyOiXXq3tb0WKQFzr3TWuPLspK4
InM2Dtr6JzXC5IOy8X8f+A1TW4lLjuBxj9JWAqaX5raodCP3x/re9e6jaVlj9a5LNWWI65jvLqut2i10vMTR1WnV8cNHyzqAGSuicx8NRES2SGRpbJGRzBBW
vWYlVxBrXPMjG8tYvb4r2TxN4H4XmV75K2hPtLb6aqI6Jm/2hzHobqgs1fJ9xzDHn9F1Da+K1xFWjw5B/aF2lelq1ddi+48jboJ1vC5Ktkxsy2LmMB/dWWkx
eO/nLgPddbtZw0zbTPOrLVTIP2oHseD9RWl/IfMwdvljE2nt4Y/Nbe+trhmo6JfpJFtVQSDd7WO6FPEVPIAWzs/0lpDJ+ZYzvlnEWnv4V0hy5j8J82XsSb76
Yn7lVuHhmKVE/RJNw9rxs/V6hZhhe/IqH9ixen+fgmJRjuaV9k/RiTRcYNil+3s71Xj9Rh+Kz0TAw63QpfYGjnsoiNmLuvbA8Vd/2d6yimxl/wD6AxP4wOU4
j+olUWPwb76anaLmRtvQrC+nh+i479imR0eKucL5cxG3/s7ituOlxNvPLuJD3UrvyVsQ/UPhsXg1m0bXGwN/et2nwlsnUA+9OEGI3/8AEGJA/wDsxWyJMQY0
j+T+JE+lKVP2fqKOmz0PjwilYBrnaPS6ztooDuJmNHa6jzV4hGb/AKBxJt+9KUgxGt5nBMRB/wDZT+SnFf6iVTZ6N+WCjjaf17b+h3URMYtZ0yXask1bVv8A
m4RiF/8A2d35LTP6QeTbBcQd/wBnO32Jiv2ZFTJLsZmSUjTd7i3uB1T3zUkvkFU2BnQg7/FaLqPFJiQ3AsQP/Z3LWmy/jkmwwTEj6CmP5Kj2Z7llVL0bUvsE
brNqRMBzIBKWPEMPgPznW7NYtSPLePtO+X8Td7qcrKMsZhld5Ms4n73Q2Vs1+WHTJvsSdPmWnpnN8OAyEG4JUjW8S8Yr4/CZK2mitbyCzre9Q1Lw+zjV2EeW
aiO/WokawD33XXZc+TzmDE5mHFa0UcTvnwUAu8D+N2w+AWGUqY8syQ0c5vsV7UT/ANIHiOdPUSOsGNu57yenvV+cDeANVX4hSY7mCm8GSP8AWUmHv/wR6Pf+
92HRWVw24D4NliWKSlwxraoWPtcx8WY/2ncvgAvQGW8uRUcbfIWW7rlanXZW2B39L0/a1KfJIZZwYYdSRNtYALoQA3cmwWNrWsa0B1z0aneG10hBNz2XnJcv
J6qC2rArQSdgU4famicgWvb1CV5Y9vzbO73VclsAJAPcsbLv+cLHr6pbg+iawEPHVQEZnRBzvQrG9xbtZZQ49k18eok36XUkoI+aVxa4ctSxFztN9NvisrXB
wHT0VSRgs0/M2SOjErTfmnSCzb9E5tnNPvtsmMgSMbFp7bLI1gkaG32HdMZaMkgE37lAOlxN7eisipnG/JNN7pGSC3b0KUnqFZtMYMjXJrmlh2FwmNu49lk3
d1RNECOdqaPetdzTqJ6XWZzb8nJhZ5d3bqkuQa7y4G9lkiYSwW59U0tvtqT2uLGgdSqIuOcbC3VY5Gh3kuLnon6rnkmuadJuAD3UsnBhBN7HonuG1z5mnogt
SxRlx3NmrFz2RJqOOob8lhle5zuV2BbNTCwAk3aL22Wu60cZu7Vf5o5LE0y6NSeYNuIx8FC1jJnXLHamE+YHmuhiic552DXW7LQrIwHFrW7c9gsFkeDYhJLw
QkYbM4eINxtZcjxSyvBmjBGUcsLpmMnbM0Ru0uaQLXBG99z9a7CmIiqJGuAJO4v0TaiO7yW/P9NgFrRm48ozySfD7FB03BWioYC+GBkcrm3JJL3u/icST8FU
WYcNinzbHSQuFbJTt/V09KRI6SUkiwts2wHMkAXK9Q8RI3PyzWQMDrSDS5zAdxcHS6xBINrGxGxO6qSh4jYTQVYwzEKanweVhAa6Fojp3A8rHp7nfWtxaq1R
coLJzNbN6eC+OJEZU4Euihmnr8akpJql/iugw6JjxGTazfEeDq5dAApqHEcXwrMUVJFjQzG1zhFU08tOxj4IhcF5kZZoI/ZIN7rS4j1L8eyxKykx0Ur43Omc
yKbRFOwc43lvcbix7c1u5Wwl2HtorMa2NlI0hrBZovuVNMrblvsl/g1NB8uolucuEdPC2OvwcF4OkNc4E7nclVXxMy9+h6uHHMPYGSsZd7RzlYLamn67g91a
c8D6HChG3zWj3I93/FQec4WTUUUTm/OidcH3NW5W9rPROKksMqXA8XosJr2SRhrcMxJhliLvmwSjcgX5Bw39CCFHcReNFJgeC1TMMqoanEZB4cTWO2j7k25k
c9lxGJYDiEmTa9sb3OpqirnbSOO4bLFpc5g97Xg/WqdosNqsRqxTU1O+aod/g2jf4/8AFeh03TarJfLY+3g8ZqqI/M5MwSPdK9z3uL3uJc5x5knclNUnX5Zx
XDIw+qw+eJhBOotuAO5teyjF6dSUllMhNPsCEIViQQhCAdHG+V4YxrnuPJrRcna/JN5rvuA8TJeK2AtkjZI3W86Xi4PkP2qzONXya5qGrrcaypH49K9/jOw6
MfMY4X1MP+76G3Zc63XVU6hUWPDayn4/go5JPDKf4bYLFiuZY5qthdQUTTUzH6Pl+aD7z9y9QcC2DEsSGYHtBnnc+Vur6EbbaR+PxVefJh4Z1OdsTwzAnU5a
7MOKx0byAdfszGl89x0s1r/rVn8E9NLST0wGnwo52BoHIB9vwXJ6lY5JyXZcHe6elnBakBbC2lcAQYqqSF23K5JCyYXdkuI0x5tqnNHucQ78SmF3hjES7bTU
MqG+5wG6kcHiD8zTNIBa/wAOQ37FvP7F5t89zst4KK44YnI6tzK2NrpH+3Naxo3JcHNAAHU7cl0+SMOrddK2ujhjpKdsj4YnP8zXSAXuLWFrHkSd1zvEmtGG
5yqHvAAONAuN9t3bLusOqYqSmDp5WROa7WXyGw9Vq61yjBRijzfVr7FJVR7NHRtwwYh4LxK6mq6R3iwTRuB0GxGrSRZwsTdv3Lr8nZjfi7amlqo2wYrQvEdV
FGfK4EXZKy/0HjcdiCOi42XHY8PpmyePGWzf1cDWiR8judmN5k+oW3k5tZiWaqbEK1rKJwjcxkFOQS9p+jK7kQDuGjkeq0a4ylB5Rr9LlbGW1LgtmmDGttYg
eq2odLQN7u6lMjdeJrXbgcis8cbXtIBBJ3FlMUenY8At8zNgDcqWiAeGnqVoRNLOhc3seS322uGsYWtPos8eDDI2KQNM3LY8t1nZCA46hdt1gGprmBgNz+6V
IQs8KwO9xdbMPuMMlgWPy+5Zo2baTuQmDSTcuHl5Jdtj0K2jXwPBdGX6W7d1kY+zd9wFh1XNhv8ABOY+4033RMhoyNjIJd0WU+dt+SZuRsbLKxmpo31HusmC
DE4WSG7vgsr2gcmHlzssQjOhvldv6IyUhpftY7p7XF5tdDIHBxJY/wD0Ssrad4P9W/8A0Co5GBmoAG2zh9qxNdqFiLei2HQvNv1b/wDRKYIHtkJax5P8JQYA
AhMDbOv1WUQuA+Y//RKR0TyRaN5t+6UG0TmbnmkLLvcR80J/gvFrxvH9kpRC+3zHf6JQYGM3ug80CBzWi7Hj+yUGndz0O+LSmWSN62PJBIbzCyBpdya76im6
XE7NcfcCgGamHmbFLp2sEpjd+y76k9jTbkfdbdSskYyYXvGwHxSXsdksjRfdp+KYAOY5ckyRgyAADbZExaQC9uq/W3JM94I+CR4IHI/Up3DBE4lgNPVAk7k9
wuUxfIkEzS4NadXPbmu9DfEFjdNMLS4Ei49Qim49jHKuMu5T1Tw3jewO8Frve1R54Z6iSIWgegV2TQMJHk+oWTW08TTcRBzuuyyK6ZrPTRZRs3Dp8XlAJPuW
IcP5rGwI9yvWamgmDf1bSR2F1rRUcbyWubuD0HNVlqJQJ+ki+Si5sh1A/aCRuQ5weRJ9yvv9Dwvc0ui27kFJHhMbSQIHAg9WlU+smFoolHMyFOQPK4fBbMHD
6oP7VleMGFsdsYCWnmdJ2W4zCYwf6j3eUrNG+cistLFFDM4fz9nWQ7IMwPI/Ur5/R0Qb/Vg+mkpnsELiB4I29Cp+okVWlTKH/kHUattX1I/kRUH9pXu/DoL2
8IX9y13UEANxFf3hR9RIn6WJRxyJUuOxcnfyBqB+0rzGFwkAiNo+Cf8AouK39Tcd7Gyur5FXpUUK7h/MT9I+9NPD2fmA4D0V8uw2HW60bTflbdMdh8TdvB59
goeokPpIsocZAndyDrJ7eH07uYJ+CvM4VEBcRuDfcg0EQF9J91iq/UTLLSRRSkfDmR30PsWzFw2eBd0dx7lcopYm6fKefZZPAiuRZvxT5psv9NEqij4dMFiW
A/2V0VBkdkQYNDdI6Fq7Lw4QdmWPfskJDL6TfvuodsmXjRFGhSYNFRsIIbcDbbmt9jxawFk1pMm/XqsjrEuJ3aVjyzOopGWNgtcc0wgtcRdN1eGACLt/aT5G
6gGt8x9AqtlkhHCyC4tYbbnsmiE6gbG3uWXQWtNmnf0VclsGMgX3uB3Ky6dPmAuQmthJFyCD7llDSB80ja+4RE4EY7Xfe57IeSPq3PZI5jgfmn6kojvuQd9r
JkjBgH6s2PNZGC4cR2SsaA53ryWQjbZQThmIEtN+qfGyw6d900RWGoAl3YBOEZvyNhy2UoYY5twUSt6+b4IbH5mmx27Ap4a476Hbn9kqSMGOEamG+6dHfTe/
vTI47GxFveslgORCjAHMILrjkla4v3HJYwfMAN79kEAuFlGcDaOLCXgjkOadIASUjr69gSD1slMYA9FZMjaYXx2CR45HqsmkW5hN0gKrJQkZ33TBzCc25cQA
T8EpYLj8lRsuDQ03ubJSbNsDcd+yVkLj81rj0+aUx8MgJ/VvA/hKlEYbGOaHi21+ajpyHyWGwC35Gub9Fw97StPwHNuQ1xPXylYpv0ZYoZI9+gbX9VG1NQWg
gG9ubitqrOkti8N2pxv80ha8o0N8o1AkN95PJak5Z4NiKxyQrj4lRZjLuN7uStDQ8sedJ6OK2mgxSklty7l6WTa/zCz9geo5hYElgyt5OH4l43LlvKeJVkEL
ZqlrBFBE4eV0z3BjL+l3C/ovMfE/JWEZHwv9JVOIS1+KskZI9tQ5rhVTXGra3lbzsOQFl6dz1hE+O4DLQCoFO/WyWCZzNYa5jw8ah1F2rytxywOagqan2qok
rppKMyvqH7XIlbew5ADoAtvSwcrFFPCObq6Z3Nc/aiEmhwmrzJh9XhdOaV80vs9bhzwD4Em3mG1rW6j0XpLFaIUBdC0MaI6MN1DqQbLztluMR5nr2d8UYz4F
7F6SzQQaqr1jUfBaP9crpWxUHtRv6epVRSRG44CKJ1rgFrW37kloUFmyMgwj/qXn7WhdFjjWltBE0bGRpPuAJ/JcnxTxEYVl3F61pBkhoiI/43X0/G5C1490
bDahFyfgp/BpsWxnKE2CwNgiw39LS4nC/wALVPJLoEWx6Ms3kNyfcsuU8pUmUopXTxxVFdPIXPdF8wfuk8yRfkDt3U1gLzQYNS0sT2gsgbHdoAPS595WzQRR
kzNlDXQGMudr5gjkftXSV8n9rZ8x1WpnbZJPs2c3mvH6LL1BUV1U2NsLG/1TGAFx9B6+9eZMdxX9N4rUVvgR0wldtFGNmjp7z3Kvji3gDMRy3VARETU361g1
XGoc7H1F154XoemRj8bku5s6KMVFyXcEIQuydEEIQgOo4YYq7Bc/YJVNFyKgMNmkkB2xIA6r33SYhDPQMY5wjk0kxucbNe0/Rv035fEL58ZLzL/JPMVLiRgb
Uxxus+NwG7fT1HNXrJ8pnCjQs8OkqRM+TzQPADf4ieX1Lx/W9Dfq7IOmOceTTujJtOKLSqMJw/C6ybEIadlHWMe6ZtTE50b2P5lwc0gtPuXN8CauSripZHEl
07JnEk31XcTf4qc+TXLDx14u4Dl7H3eDglbFPO6npX2dOY49bYnO5hjtJBtYkbC11G8H4/ZpKJ7Y2taJpmHSLADxSLAdButCGluo07dr8nZ6RGcbHv8ARcJD
pHVDNO8lC0/FpI/JTGGXjx+B5bYS0zT8Qf8AitJ2lmKU7bbOjlj+pZqCqa2qwguJDjG+O/qCPyWjnJ6drJQ/Gan8bMFa0NuXYwxtj/FyUzhNFIaZvjsIeebX
b/fzWhxTuc1Sm4P/AD6zce9WvhuBwYnhcQcbOF9LxzCy3WqEVkpKpTabRz2Ucs0uH1Dn0VM2OVw03Z86x6AnkPQK5cr4CMPZ40zf19r2O9lzWUMDkwyumMwD
wz5rhyIVhUUjWlz7auwJXLtt3fbEqoKPgTGMZoMr4HU4ti1U2joKSPXLK/7h3JuLDrcKm67P2bM4VIlOJsyLgMw1RQxQibE3t6OeT5Yi4fRG4WTizmL+VHEO
hy495ZhmDU7cRqm6RaSd5Ihab9GgF3vso81ML3ucK6W5+k8tP3hblNajHL7syxjnuaVZguD1M2qqzbm+slG+uTE3M39wsPsTv0bhLmm2ac4t2t/44eVifXPx
LExheDQ1eYcVI1exUNK2V4B5F7tg0eriF18PCbiV7K2pdgODUgPKKtxJrZD8GNdY+l1squXglyrj3Zy8WG09MQ6nz9nKDsPbtVluMqsSicHQ8Tc3tA3AdI12
6k6jhfxSbpLMvYG4E/NZidnfa0LTqshcT6Jt5soU8g//AAbFoifgDa6jbYiqlS/IS4vj7x5uKOcHfwMj/JY48VzK1hazifnYj92miP3rXfgOeoXATZCxpw70
0sEw+x4RBR4/JJofk/MwkbzacPcQPiDZPvCVPs2GYhmFws/ibnsG99oIm/ctmLEsYibpHFXObSerxCfsLU+DAc1Tu0xZKx0es0bIh/rPCkBkrOj4g7+TkTB/
i58SiDj7wLhMTGKjBFi+ZI23HE/Nkjelo6W/+ymS4ljtUSZeI+cz/DLC37mha9Zl3NNGC6XJVdIBzNFPFLf4BwK0IcJzdVuaafIeYCCf8N4UY+1yf1CUqSad
UVsh8+eM6yG1t8SDftC1vZnPv4uZM41Hq7Gnj7imDJmfdQP8hcQ/+Mp/76y/ySz7G0E5DxVw/dngd/vKuLCV8P7GlNg1DLKHzYnm2QDo7Gpzf6il/Q2XWizp
Mwv9X41U/wB5Z34LnWmF38PsdI/dEb/ucmyUmcGbO4e5i9/hM/NRtsJ/o/sa7cFyuB5242+3LXjNT/fTJMEyo83EGLA//tmo/vLM2kzfM27OHmY9+8MY/wB5
KMEzk43PD3MPuIh/vpts9kf0f2Nf9DZZv/6aPp+mqj+8nx5eytJqLmY2d7/+Oqj++t1mVs6yi4yBjX9uWnH2a08ZVzhez8gYyD6yU/8AfTZYM0+0aseWMseI
Hxsx8OHWPHKgf762DgeXh9PMv/8AHqj+8iXKmbWb/wA3+Me8SwD/AH1hflrNbTc5Dx5vo2WBx+yRHGxBOl+jI7B8GcBorc1Mtytj8+32rC7CKMn9XjecY97+
XHpT961pKPGacnx8p5op7c/6CXj62uN1ibNM55Z+jMfhd0EuHTj7dKriZOKn2wb0mFGR1/5U5yjNtNnYyTt9SbFgjm2H8r84aRyAxYrcpMBxWpiMkVNXFneW
nLSPg4Apr8PxJjiwQlzhzDoiCo3SXdkqNYx+Dl7QBm3OQ3vcYt/wWcU0kUbh/KjOhJ+l+nCD9ydQ4Lj2IVAhp8Gknv8A4QgsY33uOyk5uH2cGH9Xl6Gp9I8Q
jBP+kArJ2eGVfwruQ8cMsZJGbM8sJ7Yxq+8LYvUSNDf5dZ5iIN7fpAO/3Vsx5Hz1pJ/kZUP7aMQpz/vJwybnxp2yLX/Cspz+KtttK5o/Y1zC6UaXcQ86kEWI
9v8A+CbBgMTD5OIecI+tjiTt/sW8zJOfpBb+Q9Sy/WWtgH4rdp+HOeZi0OyzDTjqZK+M/ddRttIcqfaI52XRUnfiRm63b9In8lkdlsPBA4kZsue+I/8ABTze
F2bGeZ9HRsH/ALRf8Fr1HDrNTDZtPQvH/tOn72piwpml+SGGW5WR6TxKzUfdiAWF+BzkaTxGzY9o/wD1hb7gpKXh9nG3kw2gd/24D/dUfVZIz5T7syvDVDvB
iEZv/pAKcWE/0fZpzZWqX/Mz5mt/qcWcPwWIZVq2nfOmaH+/GHj7gtp+XOITNjkWpk9W10P5p0eWeILz/wCQdY3/ALbB+ajbYXXwryjSGWJGPLpM1Zkd/wDv
qX8lnZgbYQAzHMwP/e/T8zfsW1/JLiDe/wDIioHp7dD+aDkniFJu3JxYO7sQiH4ptsGafZoNwwQ6tWMZncL38mOyH8Vp1VDQySXkxvOEJHUYtK4fepk5B4hu
5ZRiHvxKIIHDziGd/wCSkQJ//WsQ/BTizsN1HtEU+moi3/yyzi3+LGJR96bDglE4lxzhnM35FuNu/NTLcgZ/bzylER2GLQ/iE5mQc7g+fJrD7sVpyo22ey26
j2jShwyijG2dc7RD/wDbDnD71sfoyjawhvEDOQFuuJkrK7JmcadxJyRUk/8AU19M/wDEJjsAzWwWdkbGfg6B3+8oasH9H2jWFDSsaB/OFnK19v8AnNw/BMfH
AxzSziHnBrm8nfpSS/3LOMBzSSQMj4yPf4H99K7LmbgLDJWLD+1AB/tp/UI/o/sa8rIH7v4gZzkd64o/8AsTKGDzE51ztID0bi0u/wBilm5OztLvHlCqaf8A
rK2nb/vLaZkPPkrRbLsDCOk2JRfgCpxYR/Q/Y512D01Q8acx51JPLVjEo+xZ3Zehj/qs15wi9f0rIfvKmKjI+f4QHfyaim9aavieR8CQtWXLecW7S5Txv/s8
cDvt8RPvJXwP0RwwytjcDFxEzfCR829YHW+tZD/Kgf1XFnNLR01xwuH12TJMFzI+Tw25NzRI71hjaPr1rPHknNk3LImNk95JKcfe9F8gcaP2Fkrc1tYQ7i7m
LV39kpvyWBtRmgXJ4v5jN+f9Gpgtv+Qmb2m7eHuJu9fGpv76yjJGc9J05Bqh/FV0rT/tK6+Xyiv9D2QtQ/MT5QXcX8z2bu0eFT7H4FJJV4xoLX8Wc4SuPVrq
dg+pScuS87C9uH9U71bWUh+9y0K3Cc1YYCavhzmFrB9KnpYZx/qPJ+xP6hK+H2jSZLiRGmXihnWYdQ2shZ9yGwVDiLcQM6vt3xNijanM1NSuLazBcYoXjmKn
B5Wge86VGzZ7wKNx11DW9m+zPB+rSo+/yZFCv9jrY6KWNtjnrOrv/wB5tT/ZXuG+ds7H/wDeg/Bc3h2PQYuR+jsGxjEgRzo8JmeP9LTZTLsGx2SESnIuZSzu
MPAP1F11GJlWql6Ng0m++eM8t9BieyR9FE8Na7O2eiGnUL4mdj35KDqp6miuKjKmZ6W3MvwmUj/VutVuMURcGHCMcY71wqoB/wBlRiZOKn6OkbQNaT//AFzn
g3N//GR2K2I6UPAa7PWeC0G+n9IrnG1VObWwrHBfkf0ZU/3VtQUvtJ/V0NcD+y9j2n6juFH3lttX7HQiMH//ACFnVvqcR/4JTRMlA1cRc5m3fEv+CjIsAxGQ
fq8LxJ3qGOstuDLGMSu0twvEOxLgeafeUfxe0JPgcExJPELOLr98SK1Z8DpDs/Pec5v3W4m43TH4TjEczmPwDHXOabDTQvcD7iOf1rahyrmGp3blLMkvo6nE
YP8ApOCJT8Er4l5Rrto8Noo9Ls1Z0IHIuxmRv4rGMToIntbBmDO0+/OPGZSFMxcNc2SguhyVWgnrPU07D9r7ok4b59Z8zKD7emIU/wDeU4sK76faNBuIyOH6
jHs6xu6F2OOb94KVlbXEG2cM4RO6t/Tpd/uLVxXI+dqEOkrss4lT043PsQZUbepY4n6goGircNDKkyMe32UfrzMNL4zf6TTY+lrKWpl0qpcrB0UsuLl2pucs
4gN6jGr/AHtWN1TjbGEvz9ndnr+kGn/cW/S5GzDU08VRR5XxQRyWcxxdFES08iWvff7FtMyRnFguMq1ZaNzrq6e/2OUJTGKvOCKp67FX3txFzq8jozEIrj4F
q2P0li7D+s4m54p/8o6Ij6w1a2KRVGC1EVLjuDVGFzS38H2prSyU25Ne0lpPpe61sOOJ4mDLguWscxSl1ujFRRU+uF7m7OAJcL2PUdrJ/UyNtXfgnRmHML4t
DOKObZh0LDSNP/01hbiGNBzxUcRc8uB3u2eED7GLF/JvNk7bu4f45L74YmH/AOos9NlPN72lkWRsxxWPJz4NP2yJixlMUe0asoqKiYH+cjO23Nr8Sa3/AHQs
n6KfI4E51zvI21iBjJ3+xb0eR89l1n5MrHs6Capp2/76bJkjOcAvJkeVgHN0eIwEj4ByjbYiU6fDI7+TlFptPmbO0jL6rOxp6wS5bwZry9mPZvBPT9KOP281
kxDCsx0IuzLeIygODSKWoikNzy21J8uXc8UhaH5LxwkjbV4G/wDrqPv9lv6RrSYLhrgQ/MGb3nbzfph4It7io/8Ak/hkT3l2OZwka7p+mJB9xXR0GR+IGKgG
HKzKUftYhiMEVveASVOxcHuIJjEhjy2483RDEJQfdq8OylRm/JDnSivxguFxSNlgxbOEErfmyMxaQkfWp3BOIuecnapqbGHZuwyEEnDMai0VZb/1c7BYu7By
0cZqcXyrjUOEY9hIwmsmBdA6WoBhqLc/DkaC13u5+iSorKmNgvLTU4PVoLyPrsE2vs0WxGa4L8yVnfCuImXIcdweR0lNMSx0crdMkUg+dG8dHC/x5qRqSJLN
AIFr3K8zcH8wOynxrkw1s+vDcy0rnEXAa2rj3uANgSL/AFr0rUEx+bpy5WWldXsfBrtbWQNdU+O2SIC7RtdeePlEYSJKKme251RT0595YHAfW0r0XaPwyxnz
huQeapnj9ReFlV1dp8lLWU8r/Rhfod9j1TSycblkmeHBlD8P6s4ri0VSSCajFIzt/Gz8l6XzNIX1FWbWNmM/1yvMXCmI02MUlC4aXwYsGEf51emMwSh1ZIAP
6yWMf6xXa1PEyKnmKYtdEXz0ovyB+5cRxFpo8TwyspJh4scr9BZyuA0bfWV02aMYqaKeOPD4oaiqjgdPokJs5o2tt1duAeQsuXq62LH6WCugDhFPqlaHcxfT
sfUcvgtWrGSVOE5OBv5L4O5WxT5EGaM6NwmKHN+G4pM2nxcvf4oayqjaGX1WLS1xba32rzxLxdwvD6kUVc+SKdvklOjUxpHchemsNzTFgXyGaTAnO0z5hzRW
N0HrBDN4sjvcDGwf2l88cwVjMQxyvqYwAyWZzm27XXtPpqtRtTXZHir9NXOUm15Z6FOY8OzNQg09fCZHt0Aa79LgH1F7LzhWQey1c8N9XhyOZe1r2JH4LE0l
jg5pLXDcOGxHxSEkkkkknqVt6bSrTN7XlMx1UqnOH3BCELdNgEIQgBCE6ON8sjWRsdI9xDWsaLlxPIAdSgPWfyG8Vjy/xf4ZVz9mS4i+hf8A56KVjSf7RaFP
8LQ1kTmFpJbJVtJ/hnKqzh5lbMmQcMgqp6GSlxGkqIsQgaHjxI5GSNkjuP7P2qy+EsxxOldVgPhE9ZWuEbxYt1Oc+x+u3wXldbbCyuUYvOGdbpzjK1tPwXVi
V4sSw545+Mf9Zv8AwTC0NqqM9IaqRo+LSUzFnum9jqG7MjkikJ9Dt+K2fCLqyJlrf0tp+tpXmezPQspXizalzBK7o3GoD9bmn8VdmWY7YfE42DgTtdUxx3oz
R4jiLy+5ZiFPNy7liuHK72SUsesbatgDyWPVtuES0Vk7bDi5ruW1rKYpmtY4m1zpULRvJLjfe/JTNK10h7eVc1Mwy7lE4yIxxjzp4jA97oqJwLhezfB5feo7
MmPNwrB6iSmhD6ojRC10YsXuIa37SCprMNO5vFvNsunSXU9ECe/6o7rm8biMlZhURYZQ7EqQae/69i7MHlrJnXEMnrPhRkLDeGeVqfCqGIOqXgS19YR+sqpy
PO9x95NhyAUvjmKR4fiHiTOLo2wtDWN5klxB+4KRiZoe88m6jufeq8rK0Y/mOsqGO8WiicIYXDk4t+c4fG4ut2y3ajhbXOTbJyoxnEMRbphLaOI/SB1SfkFj
FA17QJbzH9qU6j9q2IINIFtrBbTIC5YeZdw+OxrwUzYW+SNrfRbbGSvFjNI1v7LXEBZ44PRbcdPa2yyxiY3I0W0TDsWtce7m3Ke3BKZwsaaEjqC0fkpWOm9F
nZBYcll2lN+CMhwqCEhsUUcTPRo2W17OXiz/AD+haLLebAsrYLK6gVcyGfhUL/o29W2H2WT4qAQbRlwb7wpb2cFApgPVNi8EbjQ0P5ArEY3/ALSlxTiyb7MD
0TYN5DmF7uqT2VxNyQpj2XfklFOOyj4ydxEezHle/pt+Sxuomv5tBt3U17OL8knswF9k2DeQRwxjjexHoOSdHhYAsXE+ht+SmvZwnCl2T40N5DjDGggglpHI
grJ7C6+8sh9S8qWFOl9nU7F6I3kP+i4XODnta9w7tCR+E08sge6KMvHJ2gKYNP6hObTWPMH3K2xehvkjQioQBus7KFrTf8luCFKIT3Vtq9FXJvyYWgt2A+5K
HOB52WYQHvf4J3gK+PRGTXbqP0vsSkOtvutlsQCUxJgjJoSR3vyv/CCtaSjDj8xlvRoUsYbo8BQ45JUsEQKEA3AAt2ACyiE23CkfBCQwhV2DeyLdA7ummJ3d
SZgHdMNNfqo2E7iPMTrfOt/39yQxOPW6kfZduf2I9n+HvVdpbcRhgO2yT2dx5bKTNP6j4IEChQ5G4jmwO/aQ6mPXdSYhCd4I7KfjG8iPZCfo/aPyTPZD+0FN
iAFN9mCr8ZG8hDRu6FIaM9Spz2YI9mHZT8Q3kJ7K49Qneyu28ymBTAnolNME+MbyGNKT9JMNIb8wpo04vyQKYX5J8ZO8h2UzgfnLMIHd1Jinb2TjT9VPxoje
RTond0wtf3UuYB2TDTA9LKdg3kK+JzjzWPw5GG7HvjP7hsps0ousZowf/wAipsL7yGPtm5FdO3+1f71Hy4QZZA98hc8fSMUd/uXSuo7JjqW3RUcCysIIQVAb
Y1U5H7IdpA+pM9hsSbkk9Sp40o7JDSD/APKo2Mb8kM2KWPZsr2t6AFPaKh2xnkI9XmylfZR70vso7KFDBG4ji6e1vGk2/fKZ4Lnm5dc+u6lhTDtdObS78lZx
yNxFxwvv85PloxUxlkoD2no7kpRtKO1k/wBlUqA3EKyhdGNLXFrRsBdOFM4kXO/qpk0qT2Yf9wmwjcRYgcOqe2ncTe6khTDZZGUwCsoZI3Eb7GRy0tPcbFc3
jfDnAscxanxTEMJpKvEIDqiqZYwXgjlc/StzF78l3PgDskkpxp5J8RKscTkZ6OQE35+5ans0pPzr+ll10tK0jdqwmjFuX2LC6uS/yHI4xlShzRhcmHYrRxV1
HIQTFKOR6OHYjuN1K5eyxR4DhtNQ0FMylpKdgjihjFmtH/fe/W6nGUgFtlsMaYht9SyRr9lXY8YNCSkkbv1+H5LUna9nVTckvibc/Rac1Nr7fFWlBLsQpEQ2
Qg9/WyyNe4fRW57HbpdNfBpFwFhaZdMg34HDBiDq+KMCd7dDyBzH5pZIGTuaRcPHVTIItYc+1lq1dMQ/UBZYnAyKb8kHNTTUzw5jibbqRocQFRGLEtePnBO0
te0gnze5R1RTuglEsZs7uq9uxb83DNXiDlXD8+5XqsIr42vLwXwTvF3U8wHklZ2LTb3i4K8m0VSY5KijroycRopn0tSGsLgZGOsXD0OxHvXsnw/HpTKTpsNw
ei8p5up2M4v54ZHI1kXtkbtNttToWE/arcvlm9pXj7SDo3mTihw9LY3x6MTcbubpuPDNwvWNR5WNAHNuy8vYfAZOKeQmAtkLa6V9mnlaIr03PI/S3e1hyWlf
zg2LPzIiq5pjk1x7O6juq/4rYQ3MGQccom2Dqmlka0Dnqtdv2gKw5idNyBc9brlcei/ok7bfPFhYrRg0rF7ISysHlHhJM2TMmD1cn6szYlG94PRxABH13C9C
5jiJroza/wDSmW6gkAlUTw7pw7M9I3SNLcdc0C3aYqzOK+dDheLVOH0NSIqqFwkqqy21I0tsAO8hB2HQb9gu3bmyaI4qimQebM4ChzhLS4a11XWOijo3C4DG
z3c7TfqGtOp3bYdVvNmoss4R4U8x0wsbFEAP1k0puSGMHNxPToqqwrGBlvEGYo60MbY3NpYnR+JI0O3dLYn5zu7gefqo7Fs4VuICasw2mlbKAT+kqt+uRwb0
BOwF/otAC2IaZZwjmQnGM5Sj3Zk4q5rxHKPDXCsHxKaCPEI46mLD6GI3dTRzymWaR+/zySAbbANaO5Xmdb+N45XZixKWuxGpfVVUh8z3m/wHotBe009Lphtb
yzi2T3yyCEIWyYgQhCAEIQgBdvwTFL/Oll99aI/Zo5nSvdL81uljnavS1r39FxCFjsh8kJQzjKwQ1lYPVOaeN1Dm3M1Xh2B+G58TPDZWSnyPaOZa36RHTopr
gbUOfl3DXkkvfiUjHE2uS697/avJOC4icIxakrGtDvAkDrHt1+xereB0sZyzhukBw/SbZAQdjdzgvK6vRV6OpKtcHV6XCEJPC5LskNsEfqJOmnH1tP8AwUxI
/WXyDo6GT7QteCj8WnrYT08WP7bj71ifVM/Qhme6zfZmOJ7W5n71519z0ba7sq35ScLoXY04c3OppB/qn8F3uWswUGF4XEa6upaIE6r1M7YyfcDuq3znhWL8
ScKbicUzXRY44Oc17tqSJrrRFg6+QC46krucscKsCwShjq6ukbWzybmepHizzkfSLz80e63osGptq2KMnycO7rFVfEFlnb4HxCwDFa9lPR14lkleI2SCJ4je
/chrXEWJ2Ow7KwqSW+4I3aeSpjAYocZztHOY2x0WCtMUETBZpqXt8zvXQwgb9XFXFQveYyWWuW23Wptwk0b2nundXvmsZKdzI+/FTNDSGtDaOi8xPP8AVuXK
4/XRYaKXETMwiiqIKpze4ZK134Kexqr8LjPmWMN1+LQUbXjtdjxf7FAcQGMqcp4nG5geHRAFp7aht9v2rpw4aOkuY4PSuLZimzPUSCleYsF1FrfDNnVI7k9G
9u62sEoWMYGsaGxMGkNG1gtHCcNjoqekpYI2xxxRMjYxo2ADQLLq6akEMTWjmevdZEm5cnJniPCMsEJcbW2W8yDRsDdDWCKMAcllgbqWzGJpt5M0cOy3IoLA
JIKfUQ4jcLfihAstqMTC2Y44brK2HZbDIgLLK2O6zJGPJrthuniErZEQCeIgrbSDU8HZOEHotrR6XRoBHKytgg1vBSeCVseGjSmAa/gpPBK2NO6NCjANXwUe
D6La0bI0JgGr4PolERC2dCcGC3K/omAavhpRESVs6B0FkaFOAa3gen2I8Ky2tCNCYBr+EneDZZtKXSmAYfDASiO6y2IRp3uVOAY/CRossgjCXRdMAx6NkhYs
uiyDcdEwDAWW6JDGCs1003JUAw+HugR9gsukI0iyAw+HugxiyzaEugJgg1jH6IEfotgsRoUYJMAjulDFnsEaUwDCIx2TvDWUAAc0FoKnAMGmyNF91mLbckli
mAMEe3IJPDus4YgtTANcxe5IIx2WzoBCTSEwQYREjw1n0hLoCYJNfwgkMIWz4YS+GFOAajoN0Gn9FtiMBJ4QAUYBpOp1jMAtyW+Y03wxdHEk0PA9Ew047KRM
QvsmeFYqm1DJo+zeiQU57LeMSPDFuV/RRtJyaop7DklEBHJbIjH7Nk8R3U7Rk1RCB0TvDHZbHho0JtIya3hAnkjwt1s6LpNDf2E2jJr+EnCOyziMdG2RoIU4
JyYAxK5nlWbRZGglMEZNF8N00QDst4xk9EjYLdFG0ZNUQjsgwait3wh1TxE3urKIyR/shBTTTHe6lPCFk10IsjiMkQ+EhYzFvyUjLGOS1XRLG4osmaZpg4mw
WCanAbaykCxYpW7LG4oupEJVU9r2FitJgMwMbrE97KWnZsSFGT04a4PHNaso+jOnwaEzHNa6ME2dsV5PxGsdi3EfOlZHKHMkxN7G6tz5AGdP4V6/DGzNZ+1q
tb4rxTh1G6LNmaRIbB2NVYt3/WuVUu6N/TPyTWBhjOMuRQDd/jVOohtr/qtl6UmcGlrell5kyhVRv48ZLhta0VZIB/YI/BenahxeW2Gx+d6Ln6jjBt2ctEJW
G36sP3O49Qucx6bTBIwn3Lp6lomfsfMuVxen0yuLz5edzysNz9y0Itb0Sl7PJlBmOrwR/jYZE2fFZMYn9kjO41CV3md6N2K7DCuG9XiUMM+I19TWVRe6okcI
mvYZCbue8H5xv1J7WsuRwLE8PwzNUlZU1UMdHrlkY+VwaC18znXaT+0AFZGF49+nWMNDM2SlLtEcVM/Uwe7ue5O66+pnZD8nB43qmst37YPCRK4TkUYbDHUT
VEQrJ7vkqAwanC9gGgbNaLcguA4rZR/RNFV4ph8kWjw3+1wX0tm/fA6P35/SV5SOoDgFLSSA+LSEtkqGeYtc7e4HJzb7W9LqgeJGIOrq7HBWODqPCYtEUTd2
a/D1OeR9I7i1+XvWHRStsuTycrRyttvWJHkpCAhfUTpAhCEAIQhACEIQAhCEAL0/8njVLk2g/W/NxBm3O36xeYF6P+TU4MypVvc7SG4ix1z/ABMXK6ms6dnR
0Dxd/g9T0k721NcNB0+Ls7vdoUbDR/pDBZ6ZxJbJTyR2HO1yFyk/EyrxGorYsvUEFVRNl0jE66V0cMjhsRG1oLni/wBLYdrrZww52pWXdHgj2BpAZJ4sJdfo
Lkm2/Oy8HKShLEnydOzqOmi3ByOcybj1NlKgpct5iqBh9ZRyeHDJO0tjqIQfI5jrWO21uYKsvF8YNfSVUmHyxyyhh8GLkGkCzWkduS8zZ6q6vHqXFq2qe8S0
zXCWO2znNJHP9kWNgLbbncqysh5Vqq2niDayvjpdO8TZrA3t1IJUanQxl/VTODPpzskp1PhlocOaKnnhpfZZXTbuMrpP6wy3/Wa+ztV9lbMDRHGWsHMbri8m
ZeiwamiigjEUMYOlvW/UnqSe5XbUoLTbTfy81qSeeD00I7YpPwUJjjHx8c8xk7asNonAdhZ4UNi9O7FZqbD2Haqq6eHfsZWg/ZdTeb3GDjnjZ07uwKmkF+ez
pAuYxLGJsCpqXGoGGaWjniqgwDmGvBt8Vvpcx/hG6n9rPYGG0rWzvmttc6QR06KWi2JcRt2UdhdS3EIYJIWPiZKxshZI3S5ocAbEdCL2KlWt3DRyK2oI4c3y
PjaXuB6dlI08N3crLDTw2spSljAK2oRNeTMsEWy22M5JsTAByWwxt1sJGBsGtWVrLIaLbJ6zJECEXsnW2SJ1lIEHNLYIJskuUAuwTXbISu9UAwt9UhBb6p1w
ltdVA0DZOAsjki9lbADT6JR7kXKLlALYJNkXKRACUGyOhSIAJt0SE2Snkkt6oBb3AR8EJRzQCJQbI+COgQCHdCEIA+F0lvRKhAJpSaU5F7pgDdKXSlQmAJpR
pSoUYAgFvVLt2QhMAW47I+CRCYAIS6UtkwiMjeaXSl5dUc+RUdyuRtrITt7JqtjBdC3HZGpIhAKTdIhCAUGyUlNQpAtwgWvySIGygBYHogsS3KAe6YAwtRoW
SwKVRghGLRZFk8jfZGlMAYG7IIT9JSWsmCMjBz5IA9FlsAEl9lOCwy3olsLck64KQ27KMAbp3RsOifbdJYKMAbdvVHPonA7bIUpAbbdORayFK7gTkjVslSFG
QYntuStZ7FuEdtljczUbjkqYJNJzfRYJWLdexYJAqNFkRMrLlak0YtyUnMyy0JTa612sGZMgMfkraPCKyXDoI6iuEZdDFJ81zul/Tmbczay8YZRranEm1WIV
0oqayonmqZ5WtDWueXEkgDkPTovcLmmapZG02JFwvIuN0cNDmPOcMETYYocRqI2MYLBrdXIDtuteXGTp6V5yiByJAZvlCZPJduzDqh9v7Bv969SSyAt0t8pH
7S805CiaPlD4Q0N1CDBql5N+6uXP3EnCsiUEdRiTny1FQSKeipwHTzkdGtPQdXHYd1o6hOTSRtWyUeZPgxcRM4PylhYfQ0zanFKpxipo5HHQ0gXdI+2+ho3I
G52HVVjmfiLU4vwqxyeYxw4zHD7BLHAC0CaSzGvaDuGuDg4D377Lm8wcQsXzDjsWMGAYdDDCIoIGS+K6MF13FzrAEnyjbsFx2NYvJ+mI6AQa4MQlglfNfkYi
9wB731D6lWqpSmkzz8eoqWpcIv7Wcvl/CIsV4k0VO+BklPTzQ0MTXsDhYC7ufwXe4PVfzb5yqaiSmcMJfIfGbDHqdTyDbWGjmLAXtvtdc7wnaa3PWHTkf1mK
yEm1rWJA+wBXTnTLorqjEKqOINka92oaRuLc109RNSlsl2OpdpIX17JEzgjKbF8PlqaSphqqSWHUx8LtWu2+3r17qhOIdIY8Oz3KB5BJI0EdbRNH3rs8Kwqv
yvXe3YVUezTlodJC8XglB5h7eh/eG4XJ8TmyYXwxxuolaHSztke/S7YF57nna61tFS6r1js2jiafp8tLZKT7YPJI5BKjkhfRzUBCEIAQhCAEIQgBCEIAV18J
xDJkDwqkF1LLjLWTMDi3WzRctJHS4GypRXBkOeKbJmHUgAjignkraqbkLguawH15n4BcvqP/AAMzV/3Y9M9LZQgcygh/R0MbahkXiFr/ADTNjO4LWkAAADm3
cKVraevdhGIGjqPCxDRpjcd336kX+lYm1+tlxWVa12IATxEOAp2xC3bTp+7dWDgDvGowycEiN4a1/Vt+W/YaftXzO1bZ59HnU8S5Ku4hYVh1LlfEn4Y0ildh
LNJcfMfK65d+9e9/W6uvIuHR/oqkkAs50EZH+iFUHGXDnYPSZkp9OgVFE6oDL7BwuH29CbH+0VdmQhry9R3F7U8W4/gC6NtjlQmfRdNNW0xnFHZYZG4OvcjS
pujcS5wNtRFtlD0j/DHmO3uUrTO1O7bXuuZEzMo3O8bP5/KlhbtLgEA+AkkC5yamY9mEwmMOE1dSwua7lY1DAfsU/wAQXeH8oOA32dgkLLHreSSxULXTChmg
nedLKXFKWU36ME7CV2F/abEfyHr+niEGofSJP3qRp4dIWNkQfOR+yTv3W7GwLagjgzfJngZuFJwNstKFm4UjCzfmtyCNWTM8bbrM0WTIxYLK1ZkiotgOaOZ9
EruSRqsgOaALpQkBsjbupAiXcI+KRALcovtZIhAFkIQgBFroS2HdAAG6N0WHdIhHcW5RcpEfBCQQhCAEIQgHb2SblA96PihAXSXshCEghCEAJbJEIBbJd7JO
nNIhVC3KRCELBe6EIQAhCW3JAF0oCSyDe/NSQxyS6S5RfdUwVwKUgNkl90KxdIDuUJfikQCi/RFyiw7pEKsW5SXuhCFgQgboQAhCX4oA3S72SWHdIhAtyl1J
qEJF1FIhCAXUbIuUiE5AtiUbo+KLDugC6LpEIAQkBulQAhCEAu4RcpEIQLdF7pEISgdyWNw6rId0w8kBic0OWCSOxK2HNseyaWhw32VWsgjJo7qOqIz2UvKy
4K0Z2bFa8o5MiZDEGOvpSPpOLD8V5CxSo9ozjnkk/wDp2aP/AOb/AMF69rrxvp3A8pmfDzBeLqWpNRj2Z6gmxlzDVbe6dwWpPszq6TubvDhvjfKPpAbWjwSZ
xBHffb61H8VcLqcDztX4niLv0nS1R/VYiWk+xx9IXs+g0Hk4bHmbFS3DRjR8oqjcPnHApy76wFcWb8sjGITLA20+nTpvt7j3WnZYlJRZk1unWojsyeYKjEKJ
1iypbWl3zNDgGfff4BQOJ1bqLHKWnqiW1QnDSwbht7jfoB27q0Mw8M6GpjkDsLp6SrLw9lXTwMbJG8G4cDb05KCxHIQqsDxOlYXOrpf6UKqQ3fJO06muceXM
AdgOSvVGEWmmecp6VOu1TzwuTneCTAzM9DTloEsGKyh3pzLfsK9D4jH41TiR8tw6Qbe5eduFkjTxLwyeMgU+JBs4A/xjWkOH1H7F6IrTbEMQ2Gl1Q5th6gLJ
qFmw9RCWYoh6vDIMWo4nNAjkfALuHXYc/iqh+UBTNpOFeLjb+pitbqTZXNg0BGGUwBuRFov9e6pz5RT9fCSucRYuihFvc+xWXSf88P5RS/8A45fweMTzQg80
L6AeTBCEIAQhCAEIQgBCEICYwrJ+NY7htRX4dhlRXUlO4tmkp2a/CsAbuA3AsRv7+ytjhXlyqr58DwdrGysdVh8oa24kdu7T62A3+C6z5FlS+d+baB7h7MIo
pgwCxLjqaRf1DRt6KdydQTZDztgMVbSTUtLBXyRR1bm/qiHE6Dqvte4G9t15PW69u+elksbcNfvwbWklD5cTeDLgkGL5Lnqo20bqymikLRE0BszG3O1ifMO1
twF2+UuKeBPZU09a2qw4yFvmqadwaHA8tViN7lWDU4PR4iTFUxB0nhNPiDne5/77ri8XyPbA31NNPbw5g8sd2ElvxXAsrqv/ADcM37el02PfHhnFcc8do8Xp
qqooqqKrY7CZGl0Tw5o823I7K8ciS6MAoW9XQRf7AVC8VcBbgmHY+yVrHysohdzGAXuy/P4r0Hk2BjcBpLCx8OPcfwBYr4KulRR06KPp6lDOTrYGlrmjtzUn
G5oaCNlFsY0taN3EdypBhsLj5oXMiZJFD8WJPZuO2HTNOnVgkZNuumd35qGz6W0uD4zJo1Wic4C/Ygj6lLcZXaeNmFN2HiYA8AgdRMT+C0M7xtnyxiUum7ZK
N7gfez/gV2O2w2IPMT2RgMntWG0VSdxPBHL/AKTAfxUrE3kovKrW/wAncI08vYoP/pNU3FGulFHnrO7M8LdwpCJlgFqQs3C3owAtmJqsysGyyBMYE9ZMAQno
ltZDEt1IEQhCAEJCNkXBQBY90qSwS2QAhCEAvwSIQgBCQ2QAgFQksEWCAVCEIBTzSIQgBCQ26ouEAqEmyW1kAIQhACEIQAhJYI2QCoSWCUBSAQlCcpwRkadi
gdE610lggyKkt3RYBAspJACyR3NBCRUADkhCEAIQgoAQk2RsgFQk2S2sgBCEIAQhCAEJLhGyAVIL9UWCVACEdShACEIvZACElwjZAH0kvxSC3RFt7oAF+qVC
EAJfgkQgBHxRe6EAISWCW1lID4pCN/RKhQDGRe91jIF1sHzc1ic3chSRg1JBvZadQwWOykHhaNSBYrE0WRz2Ljw4NfRsjHfU4LxXS/qcRzdfnDj9Y/6qlx/F
e2sWiMlHOG7O03v7l4oc62aM+xcr41W8/wCO/wCK0bFwzsaPyb/DY2+UQ09W4BN/ttXoSd4L3W2F1QHDWE/+EHTEGxdgE1//AHjV6FlYYxa9xbmuRqeWjelw
zn8Rp4ZpLSRCx6rjc0UdNDS1DYm6H+G65+C73EJjYnmFxGa5Wvo6gNGwjd/sla1TfyJBco8o5LdX4Zh+FV1E50ronGohLAS6F7Sbm30mnqOe5XqGmrZ8RlqJ
qmn9jqppNctPq1eE8tbdt+tjtdeeOF0DZaTK+ogCWV1M4n98uA+0L0AyMU9bWsabtjqnMBPP5oXaveZYKRr2o3cFBZQRtPNhLXfBxCpL5Q4//NJiYP0HBv1S
n81dGHyXinYeYleCPtVNfKGaH8LcxAcmTE/W4FX0n/PD+UYr1/Tl/DPF55oQeaF9APJghCEAIQhACEIQAhCEB6K+TJxYyjwkwLE5sVqi/GMVn8FsUVOXOp4w
2wc53KxN7difVWPRY2OJOIQ0dDTPpcKqpvZpK2qYPEc0nzeGzpv9J3bYLxcvWXybHg4Vlv6R9oN77915PqPT6q5y1azul3NrS0QutW/wej6SBkE74mOLgyGN
gLjc2ANie5WnUR6sr1ItfVA4/HVdSQcPa697QAG+G3l+6StIPvlwfvQH615s9UlwVLx8bqpc0DleCNv/AMtmyuvK0d8Hpmj6LGj32AVIccpjUMzK0fSkhj+J
8NqvTLDGsw6MW2G2ypqXitF3+VHRRQhoDjuewKlaSMvuPLY+qjaYAkAgC/MKWga0OuAufBZNeT4KE4zxB/HDLY0lp/QsgN+R/WkbKGzGHS8PqzfzQxPif9o/
FdFxnt/Pllf0wSUj0Pirm8ySeHlnM1P9HS1wH8RA+9dn9JsV/kPZ2TmkZWwQOFnCgp7+/wAJqn4htyUTgsJpMNo4D/goI4/qYB+CmYjsupA85ZxJmzEOWy3G
DbkteHotpvNbETAOaLJyRpSq6AN2QdkDcoQAUnwSoQCA36IJslQgBB3QhACPghCATdFz2SoQCXPZL8EIQAgboS39EAiEIQB8EIR8UAlz2SoQgBCEIAQhCAEl
9+SVCAS57JfghCAE4ck1LdSgL1KLb3SXRcqwFSF3oi5SKBgXVfayNSRCgCk3SIQoAIQhACS57JUIASXPZKhACEIQAhCEAlz2RffklR8UAJLnslQgBCEIAQhC
AEl/RKhAJc9kD3JUIAQhL8EAiEJbbIBL7IOyADZLpUgRL8EvIosrAQc+SCLI5FF79EAiEJbKoETTzTnbJpdspBgfz5KPqD6KQkK0Z/RYpEkdK0OIaRcEi/uX
hmAmfNmcyRdzsfq23/zpH4L3TIPO33heGYG+HnjOETdgcyVpt7nuK0bex1dG+SV4ZND/AJQTJCT5cCnIb2/WtC9C1bC1ots3uvO/CpzpePxLRdowCa/p+uH5
L0JXNMkPPYrkajujoT/MRFVoIva4tuLrjs0tYKScNHNjvuK6uQPYHW3vzC5LNTnaZGuFgWED32WrV/yIsux5Yy5DVfyDgqaI2qsOLaxov1ZKSPuXoPBcYgxu
B2KQvBp6uSOdoP77W3HwNx8FRWA43TYXlXC6e8UNRVvmoxLUahC1pe6+sj7PUrssmz4rlamdhlc2ilpalz5qeamlLjG5tnkWI+abE89ibdV2rHF8Puasr4Qs
VbZbVJH4VZWMJHmkDxb1b/wVW8caWKoyNm2B41N8ATNHqAPyVouqYnVxIFnPbt6kH/iq046BsGAY8xvzZcMeb97XCaZ4uj/Jlt/JL+DwvzQgch7kL6GePBCE
IAQhCAEIQgBCEIAXrL5NWiowPLpbGW6ah7XEn5xGpeTmgucANyTYL1/8njDDh2AZdjG7zO57t77kuuuN1Vr4MecnS0Gflz+x6CpnHxq9ztv1n+6tNjg/BaRo
3JZGD8Ss0E21a48nPefdstVsvg4bQMHzj4N/rXisdj0aKs4ztazEsegcBd2IQR//ADI1eeWHuFCHW5nZUJxdjfNi+MTuPmdi0Jv7pmBXplR7pMNaQNmuIWLV
/kROMo6+l5XHxUnAGSG7gduSh4H6G3HmPZSsF32de7unotKtowSRSfGaNh415deBZwwOax7/AK9QdNhJzLm3C8F5txOtp4Hjp4cb/Ef/AKocp3jBHIONmX3O
ADP0FMQf8+LrV4ZP8HjVk0uPlLpxY/tOhfZdiPMo/wAGaLxUz19C7VK42tck2UhCbhRVMST+Kk6fcLowZ52ZJQDYLabsVq0425rabzW2uxgHoQkurkDg3qkT
hyTVDLAhCWw7qAFijdFrHmkKFcC3KLpEIWBCEIASi6RLt3QBug3KPikQC7hFykQgBCBuhACEDdLYd0AckXRYd0iEC3KS90IQkEIQgFAul0pqUGysA3QL9ECw
6pFUqhblFykQhYL3QhCAEIQEAp5pAl+KPihDC5CRCEJBFroG6EAISgXRYd0AWIRuiw7pEIFukQhCQQlskU4AJbJEth3UALFBv1RYd0iFULchIg7oQsF7oQhA
CEIQC2Ruj4pEIYpv1QSkQhIIQhAKOaW6alHJSBRugpPil+KsBqUXSIUAU7+9KBZA5JVIGuTORWVYnHzEI+xVmu8brTqLBbkq0phe+6wSJXc0X/OaPULw+39Z
n/O7jybjtc6/r4lvwXuEj9a0fvBeHqK0+KZxqW/OqcbrQ097zuA/7+i07Ox19H+YlODzmv46VV/nNy3f3EzAr0BVEOcdRuL81584SNEfHzFHarNbl5otb/rw
PwV91MmrkFxtS+UdCSyyIrBs7mbm25XL5lic6ls4XcPKPUcl19ZEHEjmL3uq/wCKuO1OWcmYhXU8cMksLWEeOToaC9oJIBvYAk/BatfNiwRKSjFyZRfDrCqe
rw3DqaogZM1uIGNzJACCPGII36Ec/ejEqduSs1VlJqf4VHUmms95NqeYeXY/suA37LWy02vy7XULKxsRgqMQZIyeldqYwulB0kcxz2O/RTvHPCmvzt5XHTiM
E0Eh/fa3U0/WF3K8SswzTlZXfWrIc4LJp6p0rcJlDhZ5AcR6s/MLjeKsTJYKtjwHtfQSAgjYndSOSq81+UcCnkkb4pjgebnc8tX1XK1+KVIHRzOJ50crVWC2
2I2/zRyeCByQhC+iHjgQhCAEIQgBCEIAQlYx0j2tY0uc42DWi5J9Auqp+FWbKmmZUMwWfwni4Ly1pt6gm4VJThD8zwQ2l3I3J1F7fmWgj0eI0P8AEc29tmi/
5L118n+QSU2CRu30uk+9y8xZCw2pwPNMNRXxPpfB1MMT2Eyklu1mDe2/O1l6L4GY5Dg+L4RRYgJcOlm8RkXtURY2Rx1ENDuV9+S8/wBUmpLEWdTQWQjPl8sv
FzjHR1Tr7/rPvIWN8W9PfkJYWD3gLJIwOwpxPNzQ0/2nLaqYQ0099nGpG3oAV5Tsei8FPcaw6mrcV8u36RgcPjKwq7sqygYe2225VP8AHy3teMOB2ZUUz/qd
GrfyqA2gPfVyWLV/kRdflOrpGEnYaieSl6WVsZ2N/VRVO4XBOkdtOwUrTPDTfk1wtfstGs15lHcZJtPGPLzgXb4DUW1ekq5qTGZ8uY5g+YKeIzuw2eGpMQ/w
jfmuaPUhxC6HjLGHcYMuW5OwaoaP/eBR2XcJfmfHMu4Qxwaa6qibIezGHxHfYxdld449GaH/ABvJ7DwmsbVwNe2MscGi8biCWnsSOqm6cWCjaZjYw8RgM1Ek
2UjTfNXRrWDzlnck4OWy2G81rQcgtlvNbiXBhMiALHZAFko5q5VDkxPTFVlgQhJcKAKhITdBQCo+KByRZACEIQAhL0KRACEJLgoBUIIui1kAIQhAKdikQhAC
EXug8kAISCyVACEIQCmyRCEAIQgoAQksEtkAIQhACEIvZACElgUbIBUJBbolQAhCEAIQhACEuyQbK2ACEhN0vUKoHDkhNQpyBbpEpN0igAlA7pEK6wBTzTTc
dUqLKrAIQhQAQhCAEJDZGyAVHxSbFFt0AqEIQBcBCEIATrbph57ouFZAVKBdNsECykDxySptkXJQCkrGbXunk7LGSLqMlWa8hWlMd1uP3WnPa+ywyRZGoTaQ
Hs4LwvgUut9TcjS+rqqjbu6V/wCa9wV8nhU87/2Y3OHvDSV4SymXHB2yudfUy9/S5J+9aVr4O1ol3Z0PBuUv474za1hgDBv/AJYL0BO0NcSRta+6898DWeJx
sxdziWOfgjXgdgZhYfUvQ1TcbA6vVcXVfmRuy7kfXvjp6R9RLIIYI2mSSQmwa0bk39AFQuI4a3iJVPxvGt8PeT+j6Cdpc2OD6L9HV7/nEnlcDoVanE2jqsTy
vUUNJG+YVL4op42PDS6HxB4tiSBu0EfFV3mmuxgwltNBQ4fEweWN7nSm/QEtsFq7LML4+5xOoK6xKFa4OUxbLEFPSGPDXTMa0h13tBEbtQLS0X7gGyiM44vV
5gxfBBXQsixOlqdExiB8OUOifpe2/K9jdp5EdQtTEuI2Y6F3sMDKESaPGdKIXEi7tIuCdze5v6LPSYrFFi2AUGJQv9u9rlqqmuL9UdTeNzWm9gWuGwDOXYrr
aOu6uWZmjoaL6W1LhMkeHr3OwjLcGq7hh9RJb+F7fyKn+IsxqoWtAsJInjV7wFF8JYI6rM1Vh8rXA4Lhs8H8Wua7X+4tIt7lOZzp2/ouJ4vyA39xCzzeLFk9
NWk4ngGrh9mq54QdXhyOZc9bEj8FiW5i0bv0zWsDSXGokAaBuTrKvLhR8mU5jpGYnmapfR0haXikhNnllubndD6D617e/VVaWCna8HjJyjDuUChTOcqKnw3N
uM0lJH4VLBVyRRM7NBsAoZbUXuSa8kp55BCEKxIIQhAenPk4cGY4KVmZ8ciPiTNPstO5tnxt56t+RI9OVldeO1UEcbmU9FA9nIawXkjsN+fwXivJXEfMuCY3
hcdNjNX4DZY4BBJKXR6C4DTY8tl7pocTjw+n9sEcbqhrPEaXjUQT830F7E+gHqvA9YrurvVlksp9v2OXqFJSy33K7rqCkpq57ZKHXUCwlkieGlh/Zbz2HW/W
60cSwJlfQyROD3UkvlErRZ0Twbg/uvB3+5dZiFOwYtWytN45HGUO7NcNXP0ufqVdv4tUUkkzaKiqKyGIWcWua1rvXfmNjuudX8ln5fBgpjZOWYeC5cn4nLjO
TaWSZ+qrhlZSVPfxWO0uPuOzv7S6arkvW0jOzpHfZ/xXF5Cpamkw6SeohZTtxOuiqo4mzCSzTG0XuNt7cvcupknMmLsBNw2KQ/a0K+Pu5PpNDk6Y7+5WPHsF
sWYJDv5oHfD9X+St/KLAaMWPW4/7/FVH8oHz4dmAt2Ap43fU1v5K18lvbNhNO/lqY14PvaFh1a/ppm0vynaNc2JoPznDkCpSDUbOeAARy6BRULmSO021Acz2
W5HJrADzoA6DmufB45MEil+MgvxlysQ4WGFVFx/nB+SZwre+n4rZTHMe2VMZ9AYnp/GFzRxdyw0gX/RVQPrkUVhWInAM5YNiRJDaPGKZz7fsyO8N/wBj12oP
8v8ABkxmto9nU7i63uClKYGyjKVhYS0/RNj8FMUrLtXSr5POzN2DlyWw3msUTbALYatxGAVpuU4cykZyS2TJAqYd09NAUkoQnbkkueyW9kKGSJc9kvwQhQAQ
hCAEIQgEueyLnslQgEueyVCAgHAIIQlVsgYhKbI6BVAiEIQCX9EqEoF0AiEIQAhCEAI+CEIAQhCAEJRzRdSgIhL9FIgBCW6RQAQhLdAIgbpQLpbKcAadkJ1k
hTAESA9bJUllAFSXPZKlsgEQhL0CARCEIAR8EIQCXPZKhCAEIQgBCEIAQhCAS+6X4IQgBCEIAQl+CRAITZKk3v6JUAl0qEIAQhKBcq4AGyWyS26cgGuGywnm
szlicoYNd5s0rSm3uVtzGwK0pnbFYZPgmJB5kfowLE3A2cKaW3p+rcvDOW3PfgNBTt3D4mud/Dbde1861gpMq41N/i6Kd5+ETl4iyjPfDYz2p4gPqutC18M7
ehXc6PgvID8oDFgXbnAxaw2/rWr0FOx7CRcm3YLztweGn5Q0g6PwOQn1s8L0pUwutf5o7hcjU/mX8G5LuQeIRGdu7mm3VcDmrBo8Pw+qrHyNZDGx0j3k7MaB
clWPNGWtkZ5L22XEZ7wyPGMvVNHNLLFHJp1GA6X7OBFjbuAtaqclLBjkuG4lYZc4cQ4nO/GcYpHePUtaIqN9wyKPct193G9z2vZctnTLuG4pnFmF4E1pNNBL
LXOhdZsbrDwmAjYPuHHuBzXG5moXjPNfTePWGnjo45WsNTIbOOq5vfrZXlR5VocDrMOjoKeKlo5YjI1kbbXJZcn1Jv1XXhVKufyOX+DjVaS1W/JZLgqnL+MY
ngWPw1WtjMUazwmSyA+DWw8zG8DcHkbc2ncXGysJ+YKbMmXiYwYKymlY2opJSNcZJNjts5p6OGx+xO4g5ao8NbNUTmNtBUODXtGxa/pptvqvytuqsnr6vB3x
l8dV4UTr0mIVMJjBB3McvobWvyvY7FbG6N/8nSlZHTyw33IKjyThtRi1VibqfXWfpCSxsLANcRy+tXdh1Q+iwiOmvZ8m5vy09PtKprDMbldNiM1LBJMx9ZI8
tJb5Lkcjfzb6gbdlo47x5gwSR9L7JNU1TW23IaGHoD6/crWaXUamajjODw2prsnfKSWU2VJxJwerw3N+KTVED4oqmqlkhe4bPGrouWUxmjNVfm3FH1tdKXOO
zIwfKxvYfmode4qUowSn3N2OUlkEIQspYEIQgJPK9Q+lzLhMsZAe2risSL/TA5e4r3rUiOkwxlTVOETCfEkc+wA2259gvnwx7ontexxa9pDmuBsQRyKsPiTx
mxPP1BQYc0OosPp4WNlia7eaQDcnf5t+Q+JXD6joJa2deHhLOTWtq+Ro7Di5x7bipOE5bP8ARGS3nrHDacA/Mb+4evcbeqfl7GW4vTU+YDSwUbZ5Xx1MEItG
xpedOkdGtO1ux9FRC9FcEsvyY5kqniaxsjZDUMLHfSHmTUaerS6dRgjqaGqO5wXouDhvjnhyU2BSuJbTzNnoXX3dTucQWepY429xCsOdurMYYLHTSn7XBUZl
/Dq2hdFQslbFjWFuFVh0kpsJo/2Sf3hdp9bFXRljHIMy4m6shY6ImBkckL22dFLcamH1B+sWPVeWujie5HoqJ5WyXdHG8co9WH4+08jQgn/Qd+SsbhtO2pyp
h0tt3UsJuP4Aq+43t1nE4Qfn4eCT/phdVwjqS7IWBOJHmpIRcfwBaWr/AOFG2uxZ1HKNYt05qRs54uBcX5jn8FF0dmu07E2vcKYhkAh06S4k3IHVc6HKwYJF
GcX36ONOWmDe+Eyn/wCYVBZuiDaetcH6Ga4He7TK1dDxdhEnGHApA7zfoWewtyPiFc1nkmTBsRew2/o4kHwIK7C/sM8Pys9yU7tUjje9zdS1I+4subwOb2ii
pZL31wxu+toKn6TlzXUr4PN2rklozcBZmha8Z2C2G8lur2aw8HZLdNbySoWDomp6b8UAiWyRCgAluiw7pEIA7lCEISCEIQAhLYd0bd0AC6DdFh3SIQxeaLkJ
EISCEIQCgIsUA9Et7qyAhHJOTfii+/NMgcmk3RdIjAIQhVAJbJEvxQBYhBuEFIhAt0X3SIQkUm6RCEAIS/FFrgIAF0vwSW9UcuqkDkJAlVgCEg3SoBtrHdIn
pLKGBt7JwOyTSlAsiQA8k1PTEYBCEKoBCEth3QABulIulSFSBN7JEFCgAhCBugBCEth3QALosQiw7pEI7he6UEpEISCEDdCAEJQLpFIF5I3Rbbmj4qAFkoFk
gF0qsggsCgo6lHVSBpCxkWcsrlieN+aA05+Rso2pvYqTmFwd7KLqhYHqteZaJx+fLPyni0Tm6/Fgey3vY4LxTk4l2HtHQQRH7LfgvcWYw04PVl7NbQwm3Urw
1gURwqSPV5YpC+BwJuWkPI+yy581lNHb0f5TreFFv/CCg3/9Bzf7bV6XmIAN/MB07LzNwzif/PzHo+cMElH+uAvRjy4tLXOsfVcnU/mRtz5ZH1LwJHHn2UBj
FO6spZgWabhTVSSXgDZR9W57qeYXtb0WlFPKKnmDPWHew8S6trAD4mGQnf0e8K443xy4Ll2obbUYWAG/MmK34KqOJhI4lRPJtrwoX+ErgrHpzfKeWy1t9UcQ
Fhy8hXoG24rIxwiKzBiGHSZslmxmYxinaxlDCGHwruA1PLhsHkm2/Ru3MrbjwilxkmL2GMUbwQ7xnnU0fS25fBcvxJoKqGA1MTC95MbwwG+otId9zSrBylNB
V4H7dG4PgmIa15NwWAXv8SRdcXVJ1pTj5PJdTplC5SzwzhYuFGX5W1FLFRRUpjdZrmt0vI3s4OBuF4vz/gxy/nXGsOdIZXQVLmmR3N197/avX1ZxCwHMmZ8R
imxSrocIw/Dq6dlbQ1HgGtrY47xx6+ejmf3iLcl4xx7GKjH8Zq8QqpHS1FQ/U97nai42AvfryC9l0Oq+Kdlr4a7GnXGcV9xoIQherMwIQhACEIQAhCEAL1F8
kh7Y6DXJdzBWSsAPS8a8ur098k2UNw7STYHEHf8A01yup/8Ajs6Gh/5l/ktHiLljxW0tVTymCVj3NjnaNmPBOx7gg7hczgWeqilxduKU8Dv0pABDiWFh+9VG
OTmnlqAF2u68jzVsZhghraKrpn2a0VTSz0JDVSOP5UmkzG2Smn9kxKlZ+rlOzHjVux46g/YvLVOM1tkdu2ttKUe52fEzGqTHv+caKcVNHVYbqY8C193ggjoQ
bgjmCCF1fASc1PDDAdbbk0rNz9Q+5VVDTxYvSVTqFhpsVjZorcOebCQ7+YA7Bx2IcNnX37i1uBNL7Pw6wdrmuY+FpidG4EODmvNwR0IK09bFKnCM1Nimue5a
OHv07H5wHNTdNp8PXqs4DoqubxDqMRc/9A0EM9G15jGIVkhbHK4GxMbGAue29/MSAVNZRzpiOJZglwmvpaN7oIPaJJ6MuHh3dZjS11+dnHntpXGgsPBrfV0z
s+OL5OQ4sNbHxiy84G+rCJhbt+tXG5mm0ZdqD9PwJIgfWxH32XR8Vql389OCgu2GF3aP7byftXOYvB7RHTxn5pxOKJ3qHSjb7V2F2gb8fys9oZRZJBgOFRy7
Sso4WvH7wjbddZScgoKhYBIWtGwNgp+iZYk911Kzztvck49gFsN5LXjIsFnYRpC3V6NbA9hTljHJOBsp7koU8k1KSeiRGAQhCqAQkI2RcFAKeSPiksEqAEIQ
gBCEIAQktsi4KAVAG6EIAQhCAEIQgBCS4RYFAKhCEAIQhACX4JEIBQL3SWshHMKeACElkABE8AW90IQgBOATeSXUiApCag7lIWhTgCp6bbsnKQCEg2CQkoBy
QmyS5SEqMgcOSVY7hOaUyBQbpvJL0KS11LAIQhUAIReyL3QDrWQ5NSG3VWYFR8UlglsqgErQkS3QC2CalukQAhF0myAVCEKcAEoScktyp7Acmm3RFykJUAEW
SXBRYKAOaEpumtGycFZABySpOpR8FIAhYniwWR5ssT+SEZNV+4UdVNuCpN4FlH1LeawMsiDqWBwc1wu1wsQeoXjHFcJFPmDNmGNaGtpMVnbE3oLnUAPrXtKr
bsV49zhKxvFrPjQLXrwb+vhtuufZwmzsaNvdg0+DfiHjhG9w1eHgcjTfmCJF6MqrNkFhzF9+a8/cIHMk46VAJ836DNv/AHgXoeua/T0P8PNcnVP7kb8u5Dzk
NkJ+cB17KPqJGOhn26X52W9WCUP5/WuexTEIoI3iomZE07DU4NBNvVakU2yjwllnnric/VxDpu36MP8A9ZWFRTlmUMstLbfqo9/7LlWnEGpifxCpDHK2Rv6O
du1wP+F9FZkflydloXs7woz/AKp/Ndx8QiXTUkmjexrD2VEkLS0m/m9wDL3+1V3K/EqfL02XQ8Q4Qa15dpPnmjdY+D+6wHVf9oG2wBVp1cbZcQbEdxFFuO9z
YfiuNxelhpaWKpcL3lldb+HYLXglJYaKTprtac12POOb4TSYPmmKFrCaafx2auTW7tNh8VR9rbdle+KWxjMOP0pfGx1THUWbIQAS0ssN/VVHQZLxjEqmSCmp
TL4TmsfJqGgE+v39QvcaOcY1vc8Hl9W4qx8kIhSeOZbxHLs/h19M6G5s2Tmx/uKjF01JSWUzUTT5QIQhSSCEIQAhCEAL0t8lQH2Ftj/6SP8A9NeaV6U+StIG
0LPXEj/9Mrl9S/8AGZ0dB/zr+Gej64+L7YwtAtVRC/wamV2WqfG8UdMGltVHA1wcPpDUbgpcUmbFV1bALXnpnfEkA/cpPDpAzE4yeb4nD4By8TlprB6VrgoT
NGH1FFj8xp7xYhBAx8d3EeIAXeR3odrHofeV13DzEsRzHDKzBp4aeHEqZxqnTOP6l9tBkYGn59rgt5GwPRSnGnDYTjVNUxAMnFA2Q6dr2kI+4qncmZgnyPWY
RWNLxh1eHh3m+ZKHkOt6EWNu91sWxdtLce5ydcpQrdlfcvRlDXYPh8TaTwZaSFrYGSfO0tA0gWuA07fH4rd4RVcrMWzHQ1cviYiasVviEAeLTvAbHYdNBa5l
h6d1q4BmKkimip5J42ulGzHO+c2/IjqDdS81DHl3NuWMYjAbDLUihltuPDmFg0nraQRkLz1T2twmuWeX6fc4XqT8nNcVI5P56cCe5tgcMta/PzvUXUtDa9sZ
NwMVong+hlaCp/i4f/z05fbZw04e3c9byPXMY9UGlq3vaAXtnpZAD1InYV2or8h7+P5Ge7qKl0zPJ5aipWCwbay0Ip7uPLmeS2o5Le5dWHB5qzuSEZ2WdhWr
E64WwwrZRiMzU4C6YLWWRqsQA2SaUt0mpGSIhCFUCXPZFz2SoQAhKbDogc0AiEIQAhCEAlz2S/BCEAIQhALt2QbdEiFYAkueyVJY91UCoQhACEIQAhCEAI+C
EIBPglCEIAQltulsEA0bp1kAWSqwGIS3SJwBQbI+CRCZAIQhRkC/FIhCgAkueyXqUg3CALnslQhAOG4TUu4SIAQhCAEo5pErealAL7JEpFgkRgEIQoAIQhAC
EtkiAPghCUc1KAiUbbpTyTVLAEeqEIVQCQG6VCAS6VACUc0Ao26JAbJyY7ZXAutJrCYSm3soIRlLrrG83CLppOykkwk78lqVAuOS23nutWZwCwskh6xnp15L
w1jlRUzcSc7zaTU/87TMJabGwPb0/Be7JwHPHa4XhGplkZnXOUjYTI12M1NywXt+td+S0ZrOTr6J8tknwUmFRx2ne0Eg4G7m3tIAvSNW4gaiNHqF5v4PVbZO
PUfhFxBwOUODhY7SCy9I1N33ceouuLquJo6Eu5DYgwNgMmpwdYgC68/cdKVlXX4FU1ELJ6IOmgLZm6mskc0OYfjoI+K9DV8BlY3caQL2G+68z5xxKTP2cMQl
j1OwTB5nUlLobdss7dpZT0IBuxvud3WKnzJ9kcfqlsatM8vl9is8Sy5h79T4qRsM8bSS+mPhyt9W2527K2ckZlfmDLWEQTFslTh8ppJSzYPDWgsfbpqa4H33
XFYvg/sznT1LpIHg2Y0Ob4jndNunvPRaWE11RlSeLE6BhngneBVUTr+Z7eRY7o4tPXbouhCamsZPMdL1r09uLH9pf5fqxnET0bGxtz3Av+K4XPNUMPylHUSO
sIqeSZ3w8x+vkpvBMxU+MwV2IUkniU1QwSMc7YkFvboeh9Que4x0UgyO2KMGQyRiMsj5ubdpcB3OkFTWsSwe7sn9jlH0VthGVIBQRxTQsqKqoaJq2edt26nb
knmbC9remwXR4Xl6iw7D5hhlCyRsT7uilFrtP0gAeV77LksX4m4dhFFO8UlV4cB0ObIPD8xGw3O5t6bXXY5TzHSY3h9PiVC9ro5mhxBO+wsWkfYslkb0t0k8
HzGatUnKa7nN55lwObB5Y8Xp4IYGC5e7pv2P4LzFi8dFFiVQ3D5ZJqIO/VPlbpcR6/mr0+U5hcTKLCK2GQiMP8NsZG5a4Fwv7rWVAL1vS4YoU0+50dNHEN2e
4IQhdk3AQhCAEIQgBelPkssDqKIn/wBYv/8ApLzWvTHybaqGlwjCGNdGJn1kr3tBGojS4An6lyup/wDjs6Ogx82X6PSmKUPiVFS8C7h7O4eulxWIy0/t0DW1
EPjWeCzxG6he3S91y+fMVmxvHXYJQylvhU4dUuFwxtvOS79ogEADld3oox/DnD6Wm1NmrDI7TqeXttv+7psN7dF43aklk9Bvbzg3+Kzi2uw0PNz7A5p9bSCy
qT9D+28KmVIaddJI+qaRzs2VwcP9ElT2cKTFsu12G+NUuqKCWJ3s7Q67TGCC8Nad2PBF7A6XC9gDspLh5SR4tw9hpx546llRBYddT32+9bH5IFOLYuLNPh/S
MlzfSxV4ir4p6EthM8bX2DHA2G3PfmOyv6gyLQVdPDA2SrpYmPZN4DZyWa2uDwbOB07gfNVC8Lh7VjOTZXnQ8Okpne/w3C31tXqjD4WQsaWkkkXs7dc3WfmT
Rq00V7fy9ileL03hcZsFAJJ9gZ/9R/2Lj8x+eomB+lLB9szLKf4wTa+NmDgXBbQR3B/yj1zuORukrzG3zF09KB8ZmLbj2h/B0ov7We+IZbPI7Gy3oZVERO87
/wCI/etyJ5HVbkXycCayTkEl7LeY4qHp5OW6koZNltxZrNYNthTy4hazXFO1FZkVMp33JTr3WNp6JzXIycjkIuhRgZFBtdG5Rb1SKCAS3SIOyEghCEAItZCE
AtkbosO6RCuBblFykR8ELYFukSA3SoAS2SJbDugAX6IF0WHdIhAt0akiEJBCEIARZCU9kAG6S9kvxSIVwLcpEIQlCg8kHmkQd1OSQRa6EKAKBujdHxR8UIYG
/VBKRCEghCEAICX4ottzQBui5QB6o5FCAPNFyk5oQkEIQgAC6cBYpqXn1UoCnkgCyT4o0+qkARuixCORRdOwEvdKOaCboHNR5AGyROskUsBdLdJYd0clCAvV
I5BN0iAEIQoAWS2KRL8UAWSjkkAulvZSh5AndMkNwlL/AETXu2UsGMmwRpSc+qW9wqkMa7y2Qd0h5hLsOewQlGvO61+60pZOazVL7nmo6aSx5rBJkpCPks9p
9QvC9OGUOcc6xyyfNxqrF7H/ABrj+K9wSSeZu/ULxAybVn3PTR0xuoNnDn5ytWfKOto/zMmOE7oqrjnE6F7ZGjA5rkH/AKwL0M4tjPmcQO4K88cJy3+flg2J
OBy2tt/hAvQpi0h+otueTXb2XF1Od6OjLuchn/MDcr5WxLEmuaZooyyBpdYOmd5Yxf8AicFR0eNYFk7BqTCaKrgqamCMNkqYSZLPPz3bA3cXaiSrxzfSU2LU
jaetpoauna8P8Odoe3U3cGx2uqxxaCQGSOFjY427ARtAFvgscYRsjtbOLrdE9XJZlhIpnMWaqM4lHDTiasnaPEc2xYdzu4ucPzWakxGGtwuomYwsEel0kMgs
5pA2BHrcW73utLF6AT8RMQE5PloYj8SXfkF2rcjMdPhUswkbeliLhG7yzMHmaH+gO4XU+CEIpLuaD6JDYnB8mjlnG67KGGuw/EKQeyvbYTxMILHuGqx33G59
djsu14oYnBRZNpKyR4dA0iUO5hwLTsLd9gFK41l2GtwvFqZwLg+mjcD1aQCQ6/cGyo7FsWq67KlG3EXiHAcMldJBbnUyfRFv2GEkN7m3ZZ64qySfo7jfwRUV
6KX4n4gTPR0N/wBaGmoqP8o83t8OXwXOZfzZiuV5xLh9W+IXu6Im8bve1NzTJLLmPEXTAiUzG7Sblvoope3rqiqlBrKPNW/fJ7iw8+8WH8QMrUVFWUvs9fS1
OsGPdj2FhBN+YN+n2qvEIV664VR2wWEYoxUFiIIQhZSwIQhACEIQF2cAOD2XeI3iVGJYn7TUQuOrCYiY3W6Fzjub78tuW69G4vk/BqLDKVmH0Iw6WnbpDWMD
HxuHJzXAf9+q89fJAyo/HeJzsS8RrKfC4C+QHckvuBt6WJ99l69ziCMKc5kbY4rXDXfOcOVz258l8661qLIa1Vqba4ePWTStlKMsplccO5ItOICWV78Tm81S
2b+ssSRf1BNyXciT0XV0zzXUHhN2d4IF7fS2XITUZwjMuGtjDvEkm8PY82uY4vB9BYfUusy/KfDbYAlr5WFp9HFYlLelM9f069305a5OV4kUpqaHB/FBY+MT
tDgPmEOYQ4et9/guZ4eZuhoXiili9mp5pXPhabNDXhxDtP7jnA/wuu3kWldrxCu/DKKZ1r+NU30+5v5Kn5jAeH8skp8KemqZ308o3c2TWbN9QeRb1+C260pL
k37I4juXdG3w9x8e0YBIy5b+m2tG+4HjuH3OXs+mIYbkXXhfKuKwYUKCT2aZ7KfEoaqZtLEXsFpNbg0nmfivT+BcbKaqDZ6/Aq7D8PcP+mPeyQNHVz2t3aB1
IvZaeujlracujVUx4lLls4Tixc8ccOO9/wBHx89/pSLSOk5hpdXzHYhRt+Hjx7KU4jBtRxroZnOYY/0QyVjoiCHMJeQ4W53vzUTir3UWHVeMvbb2aSOoY0jn
4cjX/bpWVPiC/Y7cFmDaPbdPUB08zLWLXED61vsdZc5geMRY7TDE4GSQw1DGTNbMLOs5uqxHoCFNCS4uNwtlM4M1hslqeTcKTikIGy56CaxCmKd+po7rPCRr
yRKRuJCyNBPJalPLYWPNbJdsFtJmJmQG3PmnA2Cw6vVPDtvVWyRgzA6k611ja5P1AqwwKBvsi1k246c0pOyjBIqDum3ISAkpgD0JAT1ThubpgCJegRZJeyjA
BCL3S7WTAEQl+KRACEW3SmyYAiEp5pEAIRa6NITABCLAIvZMAEIS9CoxkCISg2SHdWwAQl5lBFkwBEgv1TxySDmmAIhPSWTAGoT0zmmACEhsOaTUUwMjkJgJ
S3KYIyOQkubIv3TAyO+CPgk1HolA3TBIAJbbpCj4qewERYlOAslUYAzklttdOQmAJYJCE5CYAxK3qlJ2Sbd0AEJEEJN0AvNLyKbc9kG6YIyP1JqQlx6I3UjI
qLboRqFlXBIgul+KTYpUAIQSAkv2QDvgkRc9kl0wBb2S3Cx3N0p3VgIG9U1wusmyTbuq5BjDUrWp42KQmyEdzE8BYpX+WxT5HWWrI6yrJkmpUm26jZX3JW3V
PF1HSO3K1ZszRQ2RwAc92zWguLr8gN14Wxbw5uIedpmOkbrxWZw0m3Mk/ivXWdMdcYXYZSHzyHTPIBbQOrQe55LyhVDXn3OhYbD9Jv8Ay+9ablnKR19LBxeW
bXCOTw+PdH+sdIDg0+5dc/PC9NVRJaJGt5cyvM3CuOR3HzCi8N3wmqtb+IL05VF2ptnbDvyXM1X51/BuSXJBVlF7TGNTA0X5Ll8VoKanbM4tYGtFyTyXX1bv
DjJcSwdXHp6qhn47JxTxyd1TIIsrQyOFPSlxYKprNnTTEc2kg6WcrWutVJpbn2NHU6qGlhukVTmTFKSv4lY1PQTR1NMKSGMSROu241Xseu6uUwmOHD2k7ewR
H/VCpHF2sdxGzT4cYigexskDALDwtIAAHpZW5nzHHYBgmDimjY/EquhihpIpOTpNPM/utHmJ7D1Xel9yikZKLt9SsZq5wzfHHJiOGsmMFNHTxHEJ2Ps5gLSR
C09HOHM9G36kKspsNrc5w0uJ1EbY6PUBQ0TBZtmjyvI7ADyj4nmFozxPx/FG4LTyOqMNppddbUkkvrKh1i7URzueY6NAHVW/QYezD8n4feJomEsrSbejx+Cy
vFSWO5WC+SW6R4jzxGYs4Yyw821Lh9yg10HEH/y5x3/2t659e4r/ACR/hHmbPzv+QQhCyGMEIQgBCEIAQhCAsXhdxuxfhPQ1tNhNHSTGtlD5pahpLtIAAa23
LkTf1Xo7As1V/F3AcP8A0tM52H1xjL6OBvhtNzyLr6jyvzC8WDmvZvAssp+HWWHiMyTSTQgAdgHE/Vz+C871PTUxXzbfub7m9oqYWWvcvB2uFZLrKCvjrMQr
H1vssMkFKJWAPDbjdx+k6217Db1Wzgr2U0lX4sjY2iqlYC9waN7EDf3rssUBdWRtv/g38/7KrrHKGOLMOHNcyOq8WsfI6kkYHjwXRhsj3A7ANIFj626ry7ms
NncezS1NxRo8Rah0eWacFpFqyVod9dx9ipihoZMdlEdTKyDBsNnlkmL3hjXSOeSASedm9u67viRPLhTIsNonj2GadxbCTqdTvsd4yT80job25jsuLpJ4KnKc
L3xME9Y91NCwHys8xBcB+1YOJcdytylb6t0fJz7NR9ZTiHBbmWsvQy0sDWASQjSWthsGNBIG3fn1XVV8mIRYph2HQhlIZ3yRPkMYf4ehpdZrTtvY8+y4LhFj
XhYtPgLi72YvY6mnI2Y62rwj8Bce4qzMsVJzPnCWrY3Vh+GGSJk55VFQ/Z5b+60XbfqSey4E6pxu+/sjzmm0sneoSWSvcw0lNlviZh+HQVbqiKkwUM8WqAB8
0j3AANAFgHWAHoE3NGioy5iAMEk5NO9vjTERtG3Rv/C63uJAczjrGGscAMIjZZ3vJKhs74rHT4DiUTWEyNicNhyuF2IrO1n0GviGEetuEsb6vIGWqmd5bUuw
umEpadpP1YtcLr2MNOdPNvSx5LjeFtO/CsiZdo3nzxUFOx/qfDbddhKC9oLDpWVvlnEmvuNuMk8ipKlqLnsVB0VXq1Nds4LfjeWu2NiskWYGT7JdTb8is7J7
CyiYKoWWdtQCtlTMTRJicLIHjuoxst91mZKe6upFcEi2S3qsgl35LRZKe6e6Q8wVk3EG0JOtk8PuOy0o5tt908zE8kUiDZMovZK2S2y1BJvusmsKckM2RInB
1uS0xJYhZ2SiynJJm1eXkk+cma9kB9lbIH3t0Rq9E3xAgyAc0K5HA3S3WLxAUeIAo7jJkv6oJ3WISbI8SyZBl1AoJuFh1i6BKmUSjK1O+KwiRP8AFCZA/wCC
EwSgp2sHkpIyKhIHI1KExkCbI1eiXmhMjIlz2Rf0SoU5GBQbJAShF0AtykLiEJrygyOMgKTUsQIBulMgUZJHk36IuOyx+KEGQJknBk27JbhYTKEniDsoyVM+
oI1D3rD4gCcJQFOQZNQ7I1WPJMMoITTKEyhky6khf6LEZgEomamRkzAoLlijlCV7wUGR+tLrWHWlJNwoyMmXxPRIXLE5x2ShxKkZMoN0FMDjfmkLyOakZMiP
gsfiWTw4FAKTb1SXSEgJrpAAgHE3QDZY/EQJFPAMmr0Rr9FjEm6cHoBdW/JLq9Ewvv1Rr2VRkyXSF1kzXukL1OAO8Q9ka7dEzWmmUWTOCUP8T0SeIT0WJ0oH
JDZlXcDN4h/ZS6/RYw+6drCgDtR7Jjieyd4gsmvlA3TIMDz1K055VlqakWPoo2SXX12WGUkXSMVS4l3cLUeCNx9fZbMsrImm5LrdAFw+fcyVFHRez0sraeeY
6bE3m0HYkN+j8d1qzeDZgtxxpzFLjVZVzss2mfUO0AssXAG2o/UvNuXaoV0uKYhLI901VWTSPe3kT4jt/qXo2npRSQ2AsGNtZeZskS2oZdzbU47fxOWrX2Z1
6WdfwzbGzj3gtpXSXwmrG/TqvSsjwQQ0XsOuy8ycPaoR8e8skn51BVs+tp/Jenal7XRFwFvLtZc/VfnRnkeVOLLpf5e5ndR1lVQVTRHaaGV27JIgCS0mxaTc
WULgFdLhGX4aMBwMrWstY7Rt2A+JF/gFYfGXK7a2c4vBIIKyJhjlv82eMXOl3qOYPqehVK0mZK2npYppm1VNG9gdG4tJbp6btvZXdcrI4S4PB6/T3K5vDaNP
MldNRZvFVV00tHT+yOp2zyC7ZCTfcjlbluuoznjzsZfU4tB+sbR08WD4c2+xk0t8Rw97iB7guExrOxmfNRwMdVTOjJdLOxwjY3ck+bd3LlaynMH0xYbl/Dtn
GnpPajtze/5p/wBYn4LqQjKME5LGDsdPlZKtVSWEWFwlyRHFA1+oyNgaS+Q83yHdzj6k/ZZdljcLYss0lulVKPr1/mpDJVB+jMPlhBAIjZf/AEAo7NTvCyvT
uBsBWEb+riD961pTcpHokkux4EzlVR1ua8XniJMb6p5GoWPO34KHU/nHAarCcy1sLoZnMlqZPBeWf1vmudNudrjYdx3UvlXg3mzN8jfY8LfBCbHx6s+EwA9d
9z8AvffNVVWpTkkseTxlktsnu4OJQu+4hcHMU4Z4TS1eM1tEZ6ubw4Kamc55e0NJc/UQAADpFv3guBWSu2F0d9byiqaksoEIQspIIQhACEIQBe269n8EonUu
Tsnwyx6ZA65F+0Tj+K8Xu+afcV7V4YRPOCZWIvZsDn//ACbX+1cPqz/pRX7nX6as2Sf7Fz18oEtO6+1nDf3D8lV1NjLqLM09NicLpMQxJ501kTg6MNAJZEAd
2gNB+O/Vd7iDj4tPG47XcP8AVVWZ6ppRj0HskzYqyNwa3W0OaWGMl5PuFuvMrx7q+WLibuuo+ahpdzb4oZYipMGZVxysL4A2YOc4i4JsW2+O3qqYwRnjR0Zk
u2Cghc7V+85xLv8AVsunxLGKt+LSyV9dNiDaZo8CmeAGuncfIA0eguT0SxZRlrDhuXYXA1eIya6st/wUN7yO9OwW9pIPTVbZvJyNNROmCrb5Z1HC7L7q7LcV
VMJIziE5rA5hLXBt9LNxuPKPqKv/AChgMOHwQRQxtiia0MYxosAOyi8Ey/HQUUUUEemNgDGsA+aALAfVZdrQRNo4mlxAe4Way/I97rkX3qcng9DXUo9ijuJG
lnF/E3NbaZuH0zWusCRzJt9i47O1GWZbmcGkBzm6uZJudyV03EOsZBxjxG8pJdh1ORoBJ6i2wKjMeoRjGCVdOxs75HxksJDrBw3B3IXQh2j/AAba7NHrTCCK
aCljbs1kbWj3AALoIJLjZV3wczzh2fcnUU8dVG7FaaCOGupRs+GUNsbj9k2uCNt124m0EO1Wb3UP7ZcnHnF5NqpaYpWytIC2BVOZIwHcO2JWgK2NzgwyN356
gdlqyYzQ1dVLBS1bJpKVzfFDNwCeQVtxi2s6iGYgA91sCYgKJgrInxNPisH9oLZirob6XSsDuxdZZ1JGJxJAVG624Zw9ux2US2aKQ2ZI0k8gDuVsR6muFvsW
SMijRLsmAtus5naRyuVHxENAJcsvjNHVZlIx4MpldqCy+PZvRRdRUEbA7rWkr2RnS+QD4qjswNuSabJd5N1kMpsoFlY29hJv2K2RXW3vt3JUqeSdmCTE1isr
KktKiBiDfpOHontxCO4GsC/UmysppDaybZUgDmj2q3VRAqAR/WBMFawnaQH4qfkK7SY9qKYakqKNawc5AEoqg6xufqUfINhKe0lJ7SbqM9qbc2f9iQ1TbgA3
JUbydhJmoJCR05UX7Xvbr7072oWPO43TeNhJCb1ThObqNNQA0G/Pume2W5lN42Ev490Cd3ZRIrQfpLK2qafpK29MbCU8bqg1AtzUd7YwD53/AATTWMvbULlW
3ldpJio9UvtHqon2sXFjz9UvtTerwE3jaSvjHobJwnPU3UWKlpt+sCeKht93gDup3jaSXjpwqCVGNqWkfPt70oqhv5wm4jBJeOUCVRvtTT9Pb1CPa2/tA+7k
m8naSRl9Uwyi/NR5qweoR7QCQNQ3U7htN7xfVNM3qtE1LTvqv7lifVAXIOoDnZVcyMZJEzo8YqMdXBu2u3oQmGuZt5wSe3T3qvyFtpKme/MpDN2UUKxve6UV
QJ+cAo35J2En46Xxu6i/a2/tJRUg8jdFMbSTMwtzSe0W6qP8e45hI6oF7ah9aOZG3JvuqEe1WUW6qaPpt+JCaK6O9tbR8VHyInYTXtOyR1Re26iG1zT9LdO9
sB62+Kn5ENhKie5StmUUKto+kPrTm1gIvf7U3obMEoJU7x7dlGNqg42uBfuUGsAF1O8rtZKid3V10vtBUSKwDrt3TvaSbWN1KnkjaSwqCErJ/VRRqT2JR7S7
o0q24YJR06xOqD05KP8AGkP0frKaXPP0mj3usocy202zU26pBU3PNR7ntAuZ2e66YKmC+84J9FTeTgmGVJTxUX6qJjqqf/GrJ7ZGB88KVMhxySZnv1SGouop
+IMHI39yx/pJvf6ypdi9hRZLuntzTTU9lEnERzB3S/pD1UfIhsJQzk7phlUaa8O5lY3VwHW6q7ETtJMy7pwmUMa655lKysuear8iJ2ZJxkp1BbIkJCj6J4EX
iSPaxgF7uNlrS5vy8ypbTPxugbO7ZsTqlgcT2tdZozWCux+iXfKWhaNTW6TuU2qq4GtuHah6HmoCrr9Z2dte17rHKxIsoPyb8lVrdukjLppgwODQeZvcj3D8
VCmpve7idr2CrTjpxQmyLk+hqfA8GSWqbHK8uDH6HA8t9yACfgtbe5dkbEIZeEdTxCzjJQS/ojCJb1Dt6ioY/wA0Y7ah9I/YuIoaRkLvEdeWU7ueSo7DHxmk
jkYSWyMDru5m+9z71IRvI5XstSUpNm2oqPBu1M4pqWaYuAbEx8hJ6WC8sZYfG7DGO0OY42cXNJZz3/FW/wAaM4NwXLMuDUsokxjFmGGOKJ13MhP9ZKewDbgX
5kiyrDDXw09BGDrhJGoNc2/l5D8FmgsRN2mPBJcP5BBxyya8SOe58VUw6jf/AAZXrENaABpabC268mZYIfxhyTJFLHIWSVGrQeQ0G/3r1TNKfCa4XFxfbdaG
tWGmXfcrzPWEw1UdTHJYMla5hB6giy8/ZNq6KFsmB4mDR1lM80rJ3n9XIWnZt/outYgHn0XpjMlI6vpXlliSDz6bLzZinDbEsLjxCsqZYa4uvJVsYXPdVNJ8
zzceUgcmi/JRTPMdmTQv3xknBZOP4k4UyizXXRgawcMsHXvexfupjJZhqc6Yc0gaJ8NpXx35HSd/vUbXTjGMUpIpJTPJBSCnMrjcyMDyWEnuWEKZ4MZKiztj
3sFZLU0lVg9PJHDV0z9MkMmsGJw6HU2/PY2K68pqFTcjDbcqYq3wegaOBvt9e0AgNe3a+3zAuL4oY9RYTlo0z7vrjKZY4GMc64ElgSQLAXIG9t1KYTXYhgWY
JsMx6WOWrqiDS1sLC2Oq0tsWkfQkGxLeR3I7KC4jiKKnhrZx/RXTy4dW25iCQtIePVjw13wK58Wpcoyy1G+h2U8srfB8AhjqYZzSNqcSk/WPmLdTi48w3sOl
h2Cs7CHQULWiocDKDvAwiw/iPK/oFw1KytcDR0TmudDqjl0eWRzgbHnvb0HxUNnPOlPkDDhNiIkjqntPg01vPIfwHqsEqp6qagnls+eSlO2fPLZWPypM4OzH
n6KhjeDS4bAGNjYbBr3G7vL0NgPfdU0tzGMVnxvFKqvqna56iQvcb8r8gPQDZaa+k6alaemNS8I7kI7YqIIQhbJcEIQgBdjw04bVXEfEp4IKqKlhp2tdK5xu
8gn6Lfgdzt9a45Xf8mPKFViWL4hjUb3CGBnsrGNP9Y91iQQOdhb61pay10USsTw0Y7JbYNoSo+T/AEdO1jBiUskzCfE1NAD+drDp6q7cg4zhtJh+D03i+C+K
F9O5hY6zHkNaATa29tlt1WGPwmUmUR1dUdhFpDmx+rul+zfrUDQye0Z+gwQsHsMgZUTtBIDXgElvpezT6fFeMnqrdUts3nBl6ZqrVbt75LfxizsSprDyh7tv
7CrnGBFV8SauJ5bop6Jr3auQ1f8ABv2rexziPHWVzxggiqvZfE8WvnJFNGS0C4PN5Fuht6rhZsTqarKWYcx1FUal1fKKWGcx6S9o8o0NAFgbnT8EpqceWemv
ui1sj3OQpqvxsWq8yVuptN47zRQN2dIPmggdSbD3BWnwZopq1tbjlXEXVle+wH0WxA+VrfTmfVV1jlCcHipX17HxPlpS2nhjb+qo22s1rjyDj1ceysDI2UaO
KmgjrIRiTmxAuJc4lu30DcWHoPerayyMaznWaiOialNZZfuFyBkIAYb9bqbgaZaZ7rAdRtyVZ8O8UZLGcJrql0mI0NzaZ3mkg1WjkB+kLaWk9CN1aNGGOsIS
Hm9tLdyvLzXJ3arY21qyPZnmzjG+bKnEyjxlwcaOvg9jmc3o9puL+8WPwK3qSaWaLX4GlrrHeRo+z/vzVncT8lYfmvCKujm8OYNvrbG8F8TrXbbq0jmLrzec
ex3h7I6hxClfW0cR0sq4maxp6XHQrvUy+WtKPdEwml3OpxHLk7MRjxHDnVWGVzTZtVRT+G8H3g8vRSE+cuItJTRxR5zeY2/Sq4YZJPi4tufiuOj4rYdVMIkq
Gb/RlLx9gWVvE/CANQlpNuvhuW1tmu6Je2TySVRieY8efN+mM5YjO2QFjoqScxxuHUaYwAs+AnH8sMdFguacXoqdxuYvD8ZoPprBt8FDu4v4ZCLmeNvbRTuP
4rDNxso2HyTE/wAVObf7StiT8DEEd9Jm/OXsZp35sxSRsgsSKONr/g4MuD6hRmWsezTk8v8A0HmPFaeMuLn09bD7XGXHmbSXtf0IXMRcbaJzCNMfvMTwfsKz
DjLQubuyJ3oWyj8VGJLwUxAslnGjPkjBHJmDCNXQzYNoI+IcFL4Tx74h4FcvOB4zAfoGnljP1tcVTzeMuHgb0cDx6iX81hk4y4UXi2H0o9f1v5olL0Vca/R6
Cf8AKuzMy2rJeHO7luJPF/ddixP+V7jkZ8+RGH+HEwR/sKgjxkwxzCG0VB63jeT9a128VcOc4n2SiA9xH3qcTK/FV6L8rflV5nqWF1NlPD6Y9PGr3OP2NUJJ
x1z3jLH6JMBwqR30o4JZ5G+4ONvsVVxcXMNj3FNQXHuWZ3GOiIFmUrT+7c2+pRtn6LqupHfx58z/ACG7s8zA9o8LjA+HlW7HnHiEGENzzUEd/wBHxD8FVz+L
8JJtNDH7ozf7U1/FmkkN5Kt9uuhhb+BVdszJtr9FnuzJn1xu7P2ItJ/Zp4QP9lIcx50ILJeIOLgHn4ZhZ9oZdVeOLGDEeeaV3Y+Mf7qyR8T8vyfPLz+8am3+
6m2ZXEGWYcazEd5M/wCYAe/tjf7q2YM45jpWBg4gYvpHLW6J5+ssKrOPiblkc2MP+dJP3LYi4uZciJDaeE/xF35KNsyNsPSLEnzpj2oul4gY7boInMF/9GNa
suasbfFoGc81OA5CKcg/XoBXFjjJgLfmmKEdmOO/2LGeMmX5WkuqmtP7Ia5322TFhbbWdccwY+LAZoze8dNVe4fks1JmfMlNUNc3HcwyelRWue0+8E2K4VnF
/BwLNfJJ2DYnn8Fik4x0IN46eod7oim2foYrLlouJ+aaUWFfUv8A3ZGMddTrOM2Y56R0Dah9LKRbxo6dhePde4H1Lz67jXRM50M/wa5YncdcMaQ11K9l/wBt
rh+Cqq7EVaqfgvik4r5soZRozKag9WYph7JR9bNJUo3jjmZjdzgdT3Bp54z9jivOjeNWESjeNoHrq/JbLeKeX5GbsiH+cd+SbbPJX46n4L8k45ZrlOmKLL0B
6lzKh5+q4WrUcZs3yODf0xhFL39nw57j/rvVHjiZl2xJZT/2pXD8E1nFTL8JJZFS+/xCfwTEyfirLhquI+Ya/S6fNNW8fsUz207T8GAH7VjizxjLCTHmLE2u
7+2Od9hVTDjFgTRv4A/hcfyT2cZsCsbGM+55/JNsy+2teEW6/idmyJhazM9WWnmXRQuI+JYo6XP2aJX3dm3FXHsycR/7LQqx/nlwW5/qfi8/ksb+OOCs3/Ue
8Fx+4JiwhQr9ItFue8zf/pVjA/7afyQ/PGZXnfNuOe5tdYf7Kqt3HbCG/wCHibflaN7kreOmFuH/AEtp91M8ptsJ21+i0jnTM/Jub8dB7muv/upjs35rcwgZ
0x1nr7YD/uqr/wCfHDr/APSAf+yP/NDuOeGAf9IA/wCyOH4qUrCdtXpFijNuc4XXiz/jd/35Gv8A9ppWaDiHn6nbp/l9iEvfxKaF1vrYqtfxxw/m2QSengOb
+Kb/AD5Yf/imn0DXKdto21ei0pc/5xqXl0ufca1/9S9kQHwawLbpuI+borh2dsWlB5iR0Tj9saqE8ccPPOIN+DimO434X9KPf+BynbYQ41ei4puIWbXG5zri
4/zkVv8AYSUXE7OVHMS3OdTUC2zKuGCQD3eUH7VTv89mDSeUhgB6iNwTo+MOB3OqaIDpeN6jbYV21+i3JuJGeJ3uIz2+EE8m0VLYfW1ZqbOecy7UeItQ82uW
GnpiB8NKqaHjBl95s6pgA/yL1st4u5bB/wCk0x9PAkRxmTtr9FvQ55ztESRnRsw/67DoXfVYhPiz5nYnfObB3/5ph2+1U1PxgwRv9WKeUe57FqnjDgoeC6ma
P4ZiPwVdlhbbX6L2Gf8AOrQXDOcJA6uwiL7gVrScTM/tNmZwoD/Hg7bn6nKmncZcvaBfX/ZmP5LQrOM+DabQg7/4yY7/AGKVCwhwq9F7ycWeIHhlgzDg7Xf4
wYUS74DXZRcnEnP0R1SZ5pnX5MOEwlo99t1TEPGfCgfNFTv98p/JbzOM2BW/qI2n0k2+5Tss9FPjq9Ft0nG7OVCCKmty9ifrLRSxOP8AoPt9i3R8onMkGxwn
L0no2oqG/eFTY4z4OAdIiHprJ/BYzxowy5A8K38TvyTZL0W+OsvCH5S+ONH6zAsDlPZmITM+9hWzTfKcxFzneLlOiIB5xY4N/cDGqGdxuw4H/BfEvP4LA/jV
h7ibsp3A97/iFO2for8VJ6Md8phzmgDKcoeeRbi8RHx8l/sUbV8ecx1QPsGF0dCbbGasfMR/otC8/O4wYSTf2el+P/8AykPFrApBd1JTf2b3+wJtmPjpRb9Z
xI4gYgC4ZkbSAn5kFLb7S660W584gxm4zfUX9YR911WbOKuBadoSL9GyyD8EsXFbBGu+dJGOxqHfcQo2z9F1Gst2l4ncRYmbZpjkH/W0TXfipGj468ScPmaX
VOE4mwc45oHRX+IuqVHFrBGj+sIPLecj8Ev87+CM5zD41P8AwUpWIOqryj0SPlXZkoQPa8jw1V/pUOIWA+Dgh3yypYR/SeHuNNPaCpif+S84ycaMKjJ8OeL3
PlJ/BH88WHTbRy04B/icVfNvlGJ0UHouP5Z9NU6mjIeYg8dC+G3132Wi75XeIyS2j4cV+noZ8Tjbf6mlefxxZpGN/wCkgH91n/BNHF6habOe6Qn0I/3VGJeh
8FJ6Cd8qjGJDrdw+0N7fpQE/7Cx1XyoccqoT7JkaKCQDZ0+I6m/UGhUMeNVM1rWtff0s/wDJION0Lb3DHX/ceVGJ+ifipLni+Ujntpuct4M790Ty/msVR8pX
iC27mZfwVjR+0+Vypk8bIy42Y3/3Mn5pn89UDhswj1FO/wDNW22eh8dRcEXync/Hd+EZf9QZJmH71ux/Kfzcxo8TLuBvPdldKPwVJR8Y6W5MkB9Cadx/FZ4+
MeEh15IwHH/8Gco2T8ofHV6Lzh+VDmUtu/K+FO/gr5P7q24PlYYlE61Xklr2ftUuJgn6nMVEjjVgzRfy/wDw7vzTm8cMFI3cxva9M7dVcZ+ifiq9F8u+VnO5
vkyVO0/9ZiMYH2ArRqflUYuHeTK1E1vZ2IuJ+xipCbjJg8u7XUx98bgPqssA4sYXMbiooW+ha5Ns/Q+Kov2h+VfNpHtOVQT18LEfzjTqz5XsXhOZSZXljqTy
fLWNewfAAXVDxcT8H5uraBp9I3OSycUcFJIFdAf8lRX+8ptl6J+Go7fNHHTMGYpA54isTcNnc57G+gjbpb9d1x2MY5imZ49GJYhPLD0hYNEY9zWWCjKjijhz
rlr5Hu6FtA0BYoOLFJE1wcKgbbf0NoWRKXotiuJ0OE5tzTlqPRhOacWooGi3gunfIwD0a8Osujw3jzn3Bg7xMwUeKtO+jEKEOt7nM0kLgG8XKEbtMl+zqc/m
n/zuYU8+aSAH9+J7fuRpvwMVssqo+UfnWvgLI5MEonHbxIaZ8jvhqdYfUq0zHLXZ2xF9Xj1fPjNU9pZrmcS1jT0a0Wa0e5Yp+K+FWu32Mntdwv8AYiLijg73
tLmUgb6OKslKPKQUa12Oppsy5vwzDKekpMXDaanYI4jLQsmkDRsLvvvYbbrTOas6zukac0TxgjfwqKNhHu8t/qUU/iVgRN45oqc94p3i/wALJ/8AObhr2Wlr
oX7czGXH6wAVRKXottgzHh1FUQ1Ms8jKmomnIE9VVSEyzW5C53t9noupgxEtABon6b8vKfxXDT8UaKnB01PjejI3fitalxPM/EGodSYHRyU1NJ5JKyYFrGjr
v/d3VnBvl8EOcYItDgrB/LLirPi0UenDsEpjTMdbZ8zz5rEc7C/1L05P5Iw0hw0N3AVf8GMgUuQ8r01BECSLyTTEWdLIebiPuHQKwJ2ai3TdwAsuLqpKUsIw
xlueSCrn6mub4ex6BcPi0bIJ5pHkWItZTPFevqsv5CxzEcOeKetpqYyRSlodpII3sduV1U1Vn2vw+Isx9kclNI3bFKRmlrQdx4sZ+aP3m3HcBY6q3lSRgu1d
dMlCbxkqaniZDmWXwhaINfYdGtErmgfUrm4Oxfo7J36WiDTV1tRJPKRs/SHFrP8ARDftVKRNoBnWBlc55oJppYDJBMWAFz9UbtQO483uKu/DMEflnDKelwt8
s1HFqczU8ynzEk3PTe+xWz1KeIKC8nm+pahbVUibzfWU2M00jJBpZUgStkb86CQHm31DgSqzzxnqGry1W4bWwVIrhP8A0iSOncYWEt0kl/Kzr368122Lwuq6
WnADYrF7XCTk3e+/18lxnEarjiy5JSRsLYnlsMYvu5xN3E/BpP1LS0Nu2Sh7NDRamyueyPZlYy8RaPAWMlxFz45/Djf4kbdbZb7arc77bjdQHELiNlHO+W5q
VxqGV0LS+jkMDvK/9m/Y8vj6Kv8AiIwsxakBvb2RjgD0uXLll9A0/TqftvTal3MstPCNjkgQhC7hmBCEIAQhCAFfnDTjLgvC/hvT0JLq7F55HTPipRuxjnXD
XONgDbnv6Kg0LW1GnhqY7LO3cpKCmsM9A1PyqGOrCIcvj2Z7QC+eW7h3OkCx39eSyUEn6ajfXT1MkOFby1lY1xa6pe7nG229rWG3OwAVF5ewOozHi9Nh9M27
5Xbu/Zb9J3wC9NZXwBuMtoaWANbh1JIykpGtsdbwf1kvrp3A9blcTVaejSY+NYZu6OlbmoIjcUo6/FqehpZI/YaWokbBR4cwAFo5l8luZDQSG8gu1r2wVGYM
Ky5T2dRYTA2rmaBv4pNogftKzzYTBJxMh8AER4dTF9u73u0j/VaVq8H8OfjmasWrZSXOq8QIOr9lg2HLkuZKWY5OxCvFu1eCU4rZZfhdDDDMzxHz4YXyNdyB
1m49RuFzvDvE8TpctYcyCB1XIJnU9MzXpMgDjYauhAB3O1gFYmfn1meq7ThtA8UlPHPRPqauZkTHOEliWgXda7T0RwryLWZbjkjxGajn9jgl8BlM9xu57rvc
bgW8vl+tcbUaiCqafLOb1O+iyGM5kjYrKOqxh1HLRYRiFNjNPIHxS1EQjhbyD2vffdjm3vpv02uF1X8mfFcyfFsTfXPI1GmY8x00TTyAaDdxt1dc9VuMrqaW
lMskzY2QsHijkSOhA7nkuPrM0PqKuR0ep7rl7nuG1u9uQC4f9SyOEeaWpnCHxxfBJZZmpaLOebsNhjbGJvZauMNFhoMZYffZw+1TuJ5JosSlcXsD3OsXE7Kq
qHHBScRMHqmyCRtS2WikN+YcC9v1Fp+tXhTVkNR52yag5t9JG7fVZ5b6lFr0e26TNXaZJ+Dhargvhjpg40MMvXzNB+8Ih4O4PY2wuBrh3Y3b7FZtO9oaPLqA
bsRzQXXeB4b7dCeRVlq7fZ1XXFFfU3CXDXEtbRQgjl5Gj8FLM4T4eYgTSxk8twN12cbgweRoc9xA36G6kWSFspjlDRoP0VZamx+TG4or9nCOhhF/Yoj8Aszu
F9Axmo0bGi9jYBWHJUEuDGxOGw1OPL4LDU+JVQuiieGtvZzis31M15MWxHAycL6MRao4Gv8ANbSLA27rWdw2oXN3haHXtpLRf7lZODTRTeJA993R/tbCy36m
igePHDQOpA6rIrrJLOSjik8MrSm4W4bIxrvBYT2sPyW0eEeGym5ooz6GNuy7RkXhPNmbXDhfa3ZZxVPiJLGOkd1FwoWosXclwRwMXBnCDzwun9wY38kHhNgQ
kDRQ07Hi5sGAn7ArJjmkrJdLiIWAXIHzj705mhpsB5gSHOHVZ1dN+THjBwEPCXDnQ6hSRtHbSFnPCfDdFzRRgdfKNlYUTmuGgBZC6zXEC5PMKVdP2VwVxHwi
wp8dxQxPHXyDZJ/M3gzueG07h6xtP4KyoWmO9xpB5WSyzhos0AOWRWSx3KNFXO4MYJcN/RdMSdgBEz8kg4K4Ixv/AIqpruHIxM/JWjC1rXlzTrd9JyeYuttQ
6HspdsvDJwVQ7glgZb/4qph/Yb+SZFwVwaP5mGU4P8DfyVskgNHJx7pjHgC9h9Sh2zz3JOAo+EuHwC7KSMejWhZ3cK6IG/s7fqCsESsaSLWv17JHzbb81b5Z
Y7mPnJXj+FVA+9oGg/Ba1RwpoCWj2dh6cgrJfIxhLrc+aQWeCbD0UfJJ9mSlgrRnCHDgd6SO/uH5LM3hHhTh5qCEn+EKxWNLDY9BdLG9r3OsBpCr8s15GCvH
8H8JIA9gg3/dH5LXl4LYOd3YfB79DfyVnGSxA2+pOkexzBqI91lZ3SIKnHBTBb74ZT29Ym/kg8EsDcbHCaU9rxM/JWpM2zS5pDgPohJDJrYLtB9OyhWzJwVZ
/MhgcZuMJpQfSJv5Jw4MYQz5tBC0dmsb+StBjjK4tPlt1QQHaxy9VPzSYwysHcIMLaBagi+LR+SG8IsMIH9Aj+oKzWANbcu1DqnaSrfJL2OxWY4QYZb/AKGw
H1ASjg/ht/8Aokdj6BWUWnVfqsjQANyB8FHyyI/yVs3g/hzeVJER7gsbeEWHO/8ANov9EKzXaG8nWWvG8OIAG6h3SGGV+zg9hxtamid/Yb+SX+Z7DHc6SK/8
DfyVlM/UnSNgnPeG9ApVrHJWH8y2Gj/zGD/Qb+SHcFsLtvh9O73xt/JWiDccrrGxxda4srfNIrhlZR8EsK+ccNpge3ht/JB4MYRI3fCqe3+RZ+StXVb3pviD
lewVvlbI5KrHBbBx83DKZv8AmGfklPBPB3c8OpL+sDPyVo3F9nXWQAHonysf5KpHBXCDsMLpb/5Jn5JTwVwtvLDaYe6Jn5K1wNQuNgkeLjfY9kVkvY/yVN/M
thbueG05H+RZ+SwP4KYQBb9GUh/zLPyVtaiORKe8ABpIHLfZFZLGcklQs4N4VCfLhtOL9o2j8FsR8IsOA2oYAO2gfkrRcWnkAm67C9h9So7peyxWn80GH/8A
3KNvqGj8kHhDhoH/AEWM+9jT+CsvVcgBEmkvAaLW5qHbMIq48IcLc43ooQf8m38ksfB/DByo4r/wN/JWi5wHMC/uSuYyNhsRq6FR8syWVkOFWHt2FFFb1YE9
vCTDXi5oISOxY0/grEjnj1lpbcnukuXOO+yj5pDBWM/BTBJQdWE0rhe9zCz8lrDgPl0uv+haMnuYWfkrXhBtbzfFZoyHAbC/VT8sn5D4Kqj4IYHAbMwqkYf3
YGD8Fsx8G8JaP/F9OD6RtH4K0JGiznWGpNEreulSrJryQVs3hDhkdy2iiv6MH5I/mooC4E0sTSOmkKxpqqmo7OqamCnB5eLK2O/1kLTkxzCNRLsYw0O7e2Rf
3lbfPBGCvJeFVC870jAe+kD8FidwmorC1JGfQgKxZMcwnVb9MYdbt7bF/eWF2OYUd/0th5ty/pkX95YnZYZEjgmcLKJuzqRrPTSFkj4V0LXD+jMHqAF2L814
Ow6JMZwwOHR1bFf/AGlvQVtNXRmSmqoalg5mCRrx9bSVjdln7lsI4j+bHD423NOx38TQtWfhrhxkYfZoxc2NmjZWN4ken51/tWvOWFuwJ9QFR3T9hIryo4WU
BO1LGB/CFqycKMOY0B1PE4erQrKLhIbDZpWKdliWs0yDpq2WN32ezIoryVnJwkwiRt/YonD+Bv5LQdwUwfn+jqe3bw2/krThpiHHzW2vZZBGHN3LQO4VVqLP
ZfaipP5nMIjO2GU9/wDJt/JbNPwkw9ti2iib7mt2+xWQ4t1kWBt1W1CQGWAFirLUWPyQ4or/APmzorb04YbW8oCc7hZRyAF0IcOmoLv3uBNwPMmOsSA8WvyJ
Uq6ee5DSZXw4XUAdp9maXD0CSbg9hsm5oo3epY38lYZ1RiwbYBbML3EWvspV1nsrtKql4J4K618Np3H/ACTD+Cw/zHYJ/wCqaU+phZ+Steod4bzbZZWODmgN
AurK6fsbSnf5kMDA/wDFFID/AJJn5LYi4J4NtbCKX3+G3b7Fa3hag1zrB3aySaQMaAzz9ynzWeydqKtZwgwljrMw2ma4dGxtH4KWw3JVLhxafBYGtsBsLhdf
NKWN8rLnstGSUvLgW2so+ebWGyfjyIR4UXkby7LC2te2SzXtaLXuVlY4lwHRaVZ+rOrQCOlhutZvLM3YrzjRmjDIsp43hr6tjq6ajkZHSMBkkcS3y+VtyLnu
qtppG4jg9P4Yc+UQte0PG5Gm7mEH47e9dBmPDarKFdidYf6VhM0r6mSWNv6+m1bnWP8ACMHQjcAciAounrMOroY6unqzI02c2op7PaeouP8AuVnk2klj/J4j
qtlk7UpxxgqXEMkUntNVKNZpw3yU+qzInnbU38ByHRdRlfiJXUeB0r8RpasShgZ7VSN1slttuAbtdtuCtbPOMUFBV+GKlkULyJASCDyvpDeff7FNZIwgYrlS
KR0RZDUVkslPG8ebwyR9VyCbeq6cYK+GLVwY9FQ9W3G3t7IccQcXxLHo4Kakiex8rqfwKvyPu1odqLhe1weW/JPzTFXYtAx1UGRTSf0emp4XFwEjiNybC7iP
SwAUNhwbQ5wq8VlcG4VTYrIDKfmta2LS4/6WykZsx1WZMdlNFE4VJjIpYnA6qaMgap39nkCwb0HvWeOnrqluiux6CjSUVvMV9xRPGGJlNnA00btYp4GRF3qL
riFanyj8vRZXz/T4fELBmHQOcTzLnaiSfUkqq17XTPNMX+xoXLbZJAhCFsGEEIQgBCEIAQhCAsDhq/8ARGEY1irW3qQwQwEt6nsffb/RV+8CXNbgWBl3mcS6
UuPU2cfvVDZDIOX3tdaxqWkA9fnfjZXtwOgd/J7AHgjdpaR66Df715jXtuTydvQLGWdDhMftWcsyFpPiENa252t4dwPrKk+AURnghqw4Eyy1D3AbefW4fguf
NZ/JniLUeKdMNSGP8w+c4AhzfeWkEfwldbwqhjy/mvEcGY4eDJI/EaFxFg+F9tYHctdzH7y40s7GkbkXi55NCbNZyrxNx/BJLilrZvb6PVu3xHMaZWW9T5h8
VuOzuyKobM0GGRjrh8D9v9E7fDZcdx2w0VeZsVc1zo5oGwTRStNnMOgC47clwdHm+unoS6vcY9L3Q+1xi0crmm1+7T7+awPRxtxNHl+paKdc3bDsy4m4rNXm
qhbMJ4qiJ2mXdpa4eZupv0eRG+3qoKqzNTQ0/gmr9oH7EZLWe8m2/wBXxVdR49LTSSS4fL7RVsYXamvOlgsblx/DqtukoaiooW1VRFIIyCHTUwuGm/ItO7T6
7hFpFHlnDWmulHdGLN3E6mV2LYViMExiqKKUzRM0F8ZNiDcXBvvzVv8AC7iFXZoxGsw+uo6ctp4BKaulc5u5dYNcwk9iRY9CqZj8Wvk9nw2A1khbbSwHl3e8
7NH/AHsrx4V5ROVcDG/j1s8hmqJQLB77WFifotGwHp6rFqlCNWGv4PSdEhqN+G8RLNoqh8bmNiIMTvKdXUfgpMVrGOuTcDsoGlqNTXAeSRu9ib/BScLWzNad
QaSL2A5LzzeD20kbsc0TpBodpLtzbupSGQutcXefpd1CtY1ryXNGp30gs8UErZQ4TOae3NSmYHFEu6Twmta0+bms8N5Y9b9wTYrRa53ifrXeYCw25rewh7Xh
zDYi5O6zxWZGJ8I2KbC4pKl8jmeUCzG+vdOqWvpHMfC0Oa0bg8lsGYhwAbv0Ka5r5GuZp0tItcm62uEuDC23yzXhD5SJHaW6wQT2WYubDDojNvpX9VpUz70j
mOPnY4jksrXiRnLT6JF4D7mzTteYjI8N8RxuSOg7Jj3uM12DS0ggj9pOglMjC8CzOVuyAWtIuVbOeCg6AmMgHynv0PvW+2VzoQ21z2Wr4liCRsOwusIrnNkL
AC4dyLXV0kivclzI0xBwaNR2IutN8bD5depwN1is4vIcbA8gsbonvGlptb4FXyRg3xPBT6AGkkBOmrAd2sIvy3UX4b9LQ82sLEjqtunpy0ai4kHldFJ9g0jZ
D3PN7hvo1DTp2HzUjXASNHQ9eyxm7hYH4qf5K9zZ8QAAX5pr2jk/YenNa4k0HndI063ku5FMcDGDP5SNi4+9NZUEutcAD7VhjcX6gfKRzT9LBbUL2N9lC7k+
DZfIHtu3y9/VIwXuBa49FhZIC8knbtZZBqDg57bF3ryU9yo4k3GydK4lrLdEjHGR1idhy2SSnSFGComnS5x6I1AEXICxlxsffZICHOAI1IXMp+e13Ng5jumu
HmI7J7WmRtmDfsnNAEYaT51IMUYsVku7WQBulY0ab90hjdckHYc3Kc4IyK4uPRBGoW6prb6/Ns3uhzg22+56KGVMcrHxt1A2To5GCNrw2/eyUuBBBOxWOEfq
Q37lV9yxsCXxPKBZNf5GOHTosbdIcLrJHbWGn5p6qwHh7je7riyfr5W7Jxto2sCfTksEj9LmAm99uSl8dypnj85sPiO6aXCR19Nisbn6OXTqnMOpoN7XU5IY
7VaUnoVlEgc8gHdaz7hwt5u6frHK9imcDBssfqjbbcpjpByI3+5YGVH0QDd3MrITdtrbnqFfd6IawPsWs3NyOaxiRz3EAb9Ux0hcAbH80F7QBY2I5nuqOROB
zm6Wkt3JWNocB5hZOLgdw8e4rE9227rKuCTNvp+i2/UJNQjeNrdysTp2FoaHcvRIakAnbVewsVKJwO1SOkGktI9dwnSOa5wGm3qkNiLNGkdbBMc7T83kmQNc
wNduL3RqawlwZdOaDL6W7lJITGS243+xUSwXyuwsZLZST5x27rYa68jb7dgtF0gj3L9J9yQyFgdquw2uCVKlgq45NfNWa8NyXgtVi2LVTaWhphqc7Tqc47AN
a3m5xJsGjqquqJs08QonVmL4xUZIy8fPHhmGyNZWvYfmmpqTcxk/sR2t3JXM8Rs1NzPxjpsMma6qwrK8Lal1O0jS+tkB0Odf9hu4Hdy1cwZomzBMG65YqVu7
QBq37+9bG1x7GxVTnuSv6E4e0JIgytHjj/pVdeXVD3nv4kpLne/ZZoqLJR2bw9wr3Cni/urmhSU8cd3u8W+5dI6xWINoXfNcGfwyELHmXs3VXFHaMwvI0h8/
DnCL9zTxfks36LyGyF8w4fYHGyMFz3yQwhrQOZJIXFufT0MbnGeeJoFyfGvYd9150zjxExDiBiFRTx1M36Ca8imptVhMAbeJINr3tsOVvUrZorstf7GOcYRS
L8xrjbwiwid1NDlDAa+Rps72LDWzAf2gy32qCfxl4V4xO1oy4Mt1lxorcJL8PqGH0czSPhv7lUmWuFGOZlbSSwU7aahqHOZFVVR8OJ+nnoAF3AdwLX2WbG+F
jMKbOMVq4auFsbyyDD3uEkjgLNJJA0tvY9zYd1vbKE9u7k4t3UKKm1nLL4yL8pOXB8ckwnMVccXwF8wipcwSNbHPG0kBvtDGgAjexkaBY8xbdelYZ2ywktI3
6AhfLbJuIVT2NoKmTW2SOwEnMi27T6L2z8mXPFRmbIsmE1shlrMDm9hD3+Yuh0h0JPchtxf91aeu0aqW+JuQkppSXku2LTHGS7fe9gVhlcxxBN7Doeiwh3hy
uaAXahtfZLIGht3g37DdcTwZsGR4bdoG1heyc5n6tqYSHtGlw0WsAW7pssg8MC+w69/cp8EGKZviPOhtvRZ426HMdouepTYYA9wG7Q7qFldThg0xyF1uiql5
Jb8CMY545tI9yaWguDRvvvfohh0sN3kH0Q6YxN8u9+ZssqwUBsjdekjzLK3xATp8rh1WLyOZ4j26CPW90sU4Mrr3t71OSyGWLi3Ud91sOO2gaboLY4m3vzWn
PIxzidRDrXB7KG0guTaY/awPm7Jr3Xlv25LV8VoaHh5J7W3WrV1ns8EkwOvQ0u09dgTb7EXJZrCyZaiQymzRZ91qOjLpHOPTbZc3gGf6bMLaX2qA4PWVELZ4
qeeRpErHNBBjfsHc9xzHZdCS+wBbpub3PVVkuRXZGxfa8ieHpAvf4rBUi7mhtgDzcVmFy0ucdIBtstStJdTSeGf1pYSwu+aHDlf7PqVPKMy7FT8daukwLKVf
JJKyOoqY3wQQ2u+eRzbBrW8yd15mY+qw6GCofTVFOyna0T3aYyW2AJHW459leFdWz4ZjLp82Avx14dFHiUrg6lLejIXCwhH7rgCTzJXJ5+y+yrwaumbriL6d
9tLvKdr2PvXUqtVbVTj/AJPFa6+duoinHCXs46bDqZ2aKKINMrXQvkMuq5dy3uferTZWHC8k4RQYZomxipicY4+kDSSPFf2aBy6uIAVZ4RhTMVjosWrK9uD4
bDAITM6wkm2F/D7AWtff0UxBibq+EYblmB9Bhr3WlxCQXmqDffTffl9I8l1JeEux6OtJRUK0RuLQGokhwHBv1lNRCz6mQlzWvvcucB855O9vW5VicPOH7MvT
VRPnfJQyzPlcbukdY7uP/eyz5TylFR4LXNEDmeznQ1jT3O5J7+pVjNw9sLaoX0Obhrmi47ha1tr24RvQpVfPk8dfLBseM87gLB1BTG3bylUkrt+V/wD/AN3i
epw+D/eVJL2ujedPX/CPM6j/AJZfyCEIW4a4IQhACEIQAhCEB2XDippJqqpw6r+dOwmBx5B1u/TofrXpvgvAYcrZfc4C/jDp3aR1XjWGV8ErJI3FkjDdrm8w
V7L4IVz58gZanlcDI6Zo29A5ef6pXiKmjr9Pl9zizpeMeX4cWpoam5jdK3wnSRiz2uG7Xg9xb8FwuXc2T1X/ADfV1LKDMWGyioo6oN8oPLUO8bhcOb6kK4sf
pY62hkjmGtrXh5/0vyKqDiJw8fTzxzQSOgdHJemqw27mXA29Qereq4VUk47ZHWtq38ruGfcyw5rxSvrxAaSqdQRCrpCd4ZWh7XAd2nZwPUEeqhOHuCVOKYXi
DWDWGVjr9t2tKcMOfjsRoK7TQZhpo9EU5d5Khl99/pMv05tK6nhVFJSw41FM0U9XDP4jqeQ9NIs4W5tJGx/FZJycI/aY4SVn2WdyKzBlx+G4RI0tbH4/6tsb
Ra45uPwH3rqcv5ekosLpgWFkhbrItyvuPjuo44lhVfjbpcVrCRC6xZ4b3tBHQloIa0duZ6qzMOrKGuo2TU0zZ4XABskLg8G3Ldc+/USjHBaiNc5va/8ABE4N
g5fLZ8ZG97Fd1TQRwUzdIG3zgQtKItYwkkADkQFIQyC8Zab+5cW212nShWodjE2fx5T4d4wNie6k6eZxks02bbktHxi2pLbfP7rQzJXvwvCx7LIBV1cgpoHH
mHu3Lj/C0OPwWvjc8E22Rri5y7I7OmcJY3MBDXWvcrZbVmEgSW122A5fFcDlHFHvNZhdRPJJPSOD4pZH6nzU7vmOJ6kbtJ9B3XWxve7ygAAfTd1UpYNeucbo
KyPZk0+cv8MadQvzHJZ8Nncyd9vL5rKGYzRpP+CB2cOvvW/SyMZO4EgA73IV08MOJ0cchLxvsOSyumDiLEaByseaioK1w+bu3obpRVOaCGn0utmM1g13Bo3I
wyOSQnYvN0jvDEzbu3vZaQe8uuHXJT2zAPIkcRY9FOSMZN9pDWuA2BO6a6Rrja1iOawPlPhD9lvI9fikLmzuvbVZXyV2+TcjB5tJDRzCxvOlYNQaHNAI9E6R
wYbN3HrzU5G02G1A1svu4GxJWZ0rXktFwVFB48Vmhtmi6zisDdr7KVIq4kgGEljt3eqy+NsWi473WjDO8MuXXHND5rjdZMorg2XVAcS1mwTmT6G6fnOHMdlH
tnazUb7kdAsbqh3ld0dyPuTI2kncne979OyzwM1gA8lHxva9osbm9ytmnrNN7HYLLFpdyjRsStbfUw/A80mvT8UB4I5+iSRpLLdSjRUe2RrTci4WTX5bcwFr
Mc1vM2RLJZg9FHYYybUbhE7fmkmLSeWyxMe1zL33CTxDe55Ke4wKSHMPms699KNQuLcxzTWxjU652KxeG6PdnP0VcYJNgSmKQXOxTmSCN2/0uS1XOLbA3N/R
ALi8EjzWuqk4JBr26eXJYJp9QDQbELE2byBp5rA86QQOQUkJGcyPaBdpsFifUh58wcHdLLG57i06TY902VzjKAdy0C5VMl8GdkjnNA5OWeKUNGk7k9Oy0HX1
cufJPa90TW2Gw5qUQ0berxH7dFn1hjQOoWpHKHNJD9JTo3XOtp1E91YozcbJsAeQQJAXWWsZA3zAjZP8c2Nx8VYrgcDcfFPMlmNaNiOa1xJ4gvck+ia55k83
VCcGzrs0g8zyWFuqzjfksbJCx1+qa1+5bcXG9rqO5OB4BLWuBNuu6zxSFjSbm60zLpPc9kpIaw2FiUDRkfMTvqP1p0Ljo1ON7LUkkBKVspA0t2aeiqTg3XPL
y0tFwOabJICbkW9AtdkmpwA5rK4kbdDzVkTgU+VwKcxwe8X3A3K1426zYize6fG4DSL8iqkmx4/zyDYDlumMJbGQ4791rueWuNuV+R5FNfK94+dcIVwb4fHH
E0l25CwukEhDibDo5azJtQ1O2DeS13VD3XaeQ9UlLCwyVHk2Z3t5nmFhmn8WJ93G4GywSSAsa76Q5BYiDNvfTpKxJ8mXbweQcx4/VUXFbiPEyQNnknZUNaQD
dgjAt8Nl02G5gEVNTvuXRvjD43/tXG/xCg/lGZenypxEpcyU7HOp66MQVFhsXAbA/wATdh6tC5LDM2U+FwCKXVUYQ92uJ0e74XHcj3dLdF3ZV/JBOJs1SSXJ
bDcVbK+R723aXeW+9gs008cbdbI3S36NF1w2H5rw+qsYcUpJ2X5SODXD3oxviJhuEUxBxFs81vLTUpDnvPZayqnnCRm3J+TS4y5l/R2XTh8UbYa3Ej4DC1/m
ZHzkdy7be8qrMl4TFX5gwmgqLxU1XVRwyOBs5sd9wD6gEfFbdYK7NOM+31jHukcNMNOw6hEy/Idyep/JZK3DcZwirpP0fQSSVMD2ziRpDRG4XDRcncjd3vI7
LtQgq69i7s4mulNVylBc+C3+IPEeCnfheH4YGCWGKRjYohZtOwnS24HLYbBcljWOjD8tVkrmOe9zNIkn8pkeRYbHnz+C4iknzBTSan0tW+Qm7muETrn33U1B
gmK4/Uw1WM+GyKEfqaOEWaw9XOP0nfYFoV6XY02eL03T9RfcnJYRC4dgADqW0IMkGki2wvbf8VefyTat38tM2xt/qnwxFwB2uC4AqtsZq6XLtDJEHNFY9ps3
/Ft6vP4K9PkqZRkwTAavFqmJ0U2JnxWtPzmxgaWA+pF3f2lk1di+Fpn0DYoRUUX3LKyZltw9ptcLFqd4ZaeXTunCMaQ5rhvuCFrucHPDQ7Ub35cl5RsyG2Yi
yFtjusMQ0l3PSfmh3IJwmawkA3J5rVknfqNi0lvOykJG1HUaHltzcc1nE7Q0bb+ijBO35gPmO7RbmnwSuG7tt0Q2m4xniSAg29UPkLrscNh9qZEA1hcJAU0t
c4k6gbdDyKknAtTMwMFzZ3Y8isDahrWOcAdXryWCqnDyYzZrgbaXHdakk0mpw1aRbyjqfesUpGRQJAYnoYBNbna4WM1jfOXj3Duoid8gLXcwBueyWKr1je+m
1t1Tey/x8cEm2pAlaOlrqHzTXigwLE6kkARUsr78tgwlbZma0DzaL9Oa5TinVa8h5hAF3DD6jT7/AA3LPW9zwYLViDInCsOp8W4f4LS1tPFVshoINUcjA4Fu
gWO/Y/eouKjq8vC2BY1VYYOlLUONVS+7w3m7fe1wS4RmEswvD44LahTRaADuRoH2eijcx1BkYKmIOZCfK6MD+rd2PYHoqwjZvbTPASvcHug8MmMN4y+xVYoM
y0bcLe5+huIQO10jnX2Did479NVx6qXzvxEwrJdJFLiM73PqXEU1HTt1zVBG9mt7DqTYDuqbzDVCrpIdQa8Ssc17SLgi5Fj7wucw+l1Vb6ipqp66aGIQMlqX
ajDTt+bG3sB9Z6roKmMvukdCrrVkIOMlllnUOZMM4iYRU1LKaSDRIYaqhqgC9judnAbOBFiDyVc5ly5g2Hn2SGnDppQXkF7tMMQsC4NJsCTsPX3KVyDXQU2d
q+na8NbiNA2RrXnYyROP26XLksexx9ZJPWRjXU4pUmGBv7MTTZnw2c9blUHu+3sdmq5amiNkl9zOcxqqixLFIMOiZ4cDB55BsWMHKNp5NHdd1w3xOhlpMKpn
1EJqg1obEJG69tuV1xcGD0tdm4wzNElFS0+p7Hv0iS58t7bm+5t6LsIclYbiUd3YVDHTxi7pi1rBGO+rp8N1t3SgsQZr2dSWkn8cVlnV4hmXE6mtxShwesio
qFkxilqhTiWWaUW1BpdsGg7X6kHsmQV+dqZsuIR4/HiQ0+Aaatp2MZM0g3ALACCO+62sCwTBIG4d4FRLPhx8hdCNIBB81778/rvdTWKVlLDN7KaFkbYfIPCl
NgB/3uuZO2UHhdjg26/USm7N2DzB8qLM1PmnNeEVLKV9DWR0ZiqqeQDUx4dt5vpAg7FUuvX3FLhnhWecKc5sopsSiuaed7Bf+FxHTkvJ2MYNWYDiEtFXQugq
IzYtPIjuD1HqvbdM1Fd1ChHvE2YX/P8AdLuaSEIXXMoIQhACEIQAhCEAXsL9l7I4O4c6kyzlijJ1eDTuqpPdpt97gvI+XsNOMY5QUQ/w8zWH3X3+y69wZFpT
HJVva0aYooqRpHUk6nfguD1axKCj/k7PTYZcp/4OzrmCehrbG1mPG/oFs5owqE5JjnlIHhVDS5z+QGkXKi6quZFQzt0+aecRBo63d+QKj+KWNTHIVVh0T9Bq
JWsB/is38V5NZ7ncnLbFy9HI5fyWzO9ScwYhC50IuaCJ8haynjuLOsOcjufoLBTGIcPovGbK2umpnQk/rRJZ7Iz84ahvpIvsbroYCzA8vU93MbLMG09M0cg7
bUR93xUt7FHR007NDaioNM8vLm3DTpOwHU91oq+crMt8Hz2y+2drlk5mkwkUsUVPDURQ0rBaNsDC6O3QXA3WjVZUrsEqXY1g0bauIm9ZQ04sZgOb2tPKQe7z
cjvYqRjjccNqH0h9me0btLbhr9NwQDzB7KIynnjEM3YMyenNNhb26opnQAyTAjYlurytBG97HYpLe23HsjJoY3TtzU+Ts8IxBuJ0kdVHI2ohlbrZIRuR7unY
joVKavCDXt+cNxY23UFhtPDhtJ+pLnAvMj3yO1OcXbuN/X3KUjqBKzcFzmcgFpuPPB9Ii2opz7makrTJLI8G2knzHe65bNmIyMx/CA8Wj8Kp0u6+JoaAf9Eu
U4wPjma9wDGfsd1DZ0wv26liIlFPURP8SKV24aQLbjqCLgj1WSEE5OPs09dW7qJRh3NeXE24fmDDq4t2ZTVLpyDzjaxrt/iB8SsnDqeskzW6pkmkkrKjDzUY
jdxLWvc8GFluTdDbtA7XWvknDmZkwnEqqvFn1LX0TWxn+riGztJ53J6n0HRdfgOF4fgtKYaKmjga8a3lt9Tnd3E7k+8qcKuGx9zlaPSXRUHJ4SyzrIassiDS
Bo5gX2Cy1OKxxUniySRxxAWe6QhoaPUnZVfn7PlZgTKLCcKlZT4hXB8hqpmaxTQtsHOA6uJIAvt1K57LOGR5jkNXmDF6zFIIXEtjr3h8bCO0QAaXk8udrFY/
jxHdNmTV9Tq00/jSzItWm4nYBG1rf0vTSOvbTTuMp+poK6jB8YpsawqmrKKcVFNO3xI5m3s9vcXVN50zCzBsm17sOgMHisbSwubYPLpHBgO3LZx5K0sAkbSY
ZRsbGIoo4gxkbdg0AAAfYFEY/ZvwNFq56zLa4R0LHu0G9w642siabzu22Jvda7apzmteLklBkDowXi4J5LJ2R0cYN1lQwizfMO5NltxtJaC0n1USJGhp2WxB
UmS7NZbfkpyUaN4uLXkB19rpj5he/P0WtBIfOCb22usTpbAk97KWyEjejeQQGEWtcphI81yAR0utVswIGnayxvmDGvc6xupyicG6JnMY9t9y7bsAsclZ4dgb
m4uLKvs5YnV1uY8Ow+jrp6IUtPJWySQn6R8kVx9IbPJB5hY6PiNW4jF7PTYDPUYnTvMdY0yCGmi7ObK4WeHDcAAkA78lO5dsmnLVUwk4yeMFix1hIu06T6rK
x5kcWgWHdcHHieZCPEklwKFj3bNImcWDte41fUFK5bzTVVeKewTNpawgOM1TQCQMgI5B+u+56AG/pZVhZGTxFlYaym14gzrxM6Fux5rZEhezUABbn6rTkex4
FjdNM1ri5WwmbDWSRbI8jpzunuqHMAJHL1UdHIR1TvELr9gr5K7Td8a23NK6Uk7rRbOXO+bcLI+Q6rX2KjIwbTqkDYdkjJi03IuOy0ibEW6ckr6oEam7Ac1G
4lxN11Q5unqD1unCocCRqso1k1rAnYJ4mLiTa9uatkjabr5S+25Nut0usne9trKOfNdxtt6LZZNtz+tV3IjBsSSadPvSGQlpFufqtOWoJcBcWHZBdq3U5Jwb
QqA0NIBue6xe0v8AEde3vWrIDptrL2hMdIWWIFyVVvBbBJNqXHT1ISlxHMah71HQ1VnXOzr2TnvDt2PPuUqWSjRuteWyanWuszJt+Y+CixOHbdVljlLTYm5V
iMG+anS0eUbppqn6tJHlHJaxdrYx30T0SCYuJueXJMk4RuNnOrssbqrz6h80LXMh533WuZjGw6Qm7A2kj4x5nkeSGz6Xk2BuLKPbK59uiyatr9U3EYNoS6jq
G4Ca6Q91gc6zWnusbpdBAe6xTdgttM7pt7H608T6Wgje/RaUjxIS0b2F7pWPAcGnn0VNxODebUFrgdP2pJKhwaCtVlQA3zHfoEklVqc0GwHYq24YNsVrtBvs
PRZWyuB2+vuowSlg33HZOFSHO3bb1upzwVaJHxS5x1bHusbqgNaQT8QtR029mODh0BWN02o2bzVHLBKizZfKfCLQ4D4rXErdQ1O8x7LWdMY3ctYPUo8cudfQ
FhbyzKo4Nt8lgGjYjqU5zvK03ueyj3VOuQj5p6ArLHVXcAL3A3TKG1o5vibk6mzvgUtHURmTU23brtb3LxrnTh5mPI9dM1lPPiFDe3ixs1PA/fZ1/ib9i92e
0Xcb7jsVFYrgNFikf66MBxublu91vabWSp4ayisoPvE+eBq8PfIfaYGibkRIC1w+DhdbdDWYbBI0sDGMvchr2gn4r2liHCelqZNQ8NzSL2LQfvWieD1DGb+B
T37+G38l0/xGrHYot8fB5mpeI1LhcOinw2m5Wc99RdzveVki4v2cQ7D6Qt7eMQvTjOEtOWktiiLe4Y0/gnx8IKORoL4YWuPeNv5LH9fT5MmZvweZDxVhe0n9
HUjb8j45UbVcR8Wxg+z4VRsY87f0KJ00l/Q9F6uk4OUcXmMUB/zbfyUnhnD+gojGHRsLRY6GtsPqCfiNMeyI/qS7Hm/hjwRxXMGKwYhmFj44NYk9lcQ98jhy
8Q8rfuhewsEoosKpY4h5QGgWtZasFPBQNYyJkbdriw3CyPl0nVcajzJK4up1c75duDLCprv3JUVYuCPKB5bW2TH1JbIW+Vrj9qjNbml1nFzehPRZGztl8paX
OHZau5FtpsVEniOOg6T2KaxrmNeX+drbGwWtd3+EBA7Hmsksrg0R6Ty2N+aJk4M3tPiTNdGA487HoOyyvqWkna1ufoox7w4Fp/Vu/aCxxuMDtMshka75r+oU
b2TgkxXBvPy+4KFzjiuIYThUdTh80DHmrp4y6piL2aXyBpBAIPUHY9FvavIQdLm91yvEDEGR4PT0pO8tfSMaPfM0/grxlya92Y1ya74MuJ43mXDZT7bhEFVT
tJBlwuYmTbmRHJa/uDrrYwnNdLjlKaiim8djXaXhwLJIj+y9p3afQrJiOLthqZGTDyOeTvzaL8x/33XHYthbZ8U9sop/YcVbt7SxuoSx9GStv52/aOYWLepd
1g4Gn6pOEsWco7s1utjnEEtHcWssDpAQXxvAPYG64iWpxqCpkmbXxT1LHWbhsTAKd46t1ka9R/a5A9CFOYZjFPiWGwVdMf1cwvuLOB5FpHQgggjuFDjhZTye
i0utq1LagdHHK4OGposORPVROb6VtZh9ZEWeJFLEWyMP7JBB+9bTJ73PMnmuT4l53pcp4PJNLCamqmc2npKJjrPqZXcmDsOZJ6AFXqy5pRM97jCuTk+Cq8r1
s0uXKWGQllVQg0c4J3jfH5bfEAH4qRlzPW0+prnieJw0vZMLhze3dRGC4JVQmonmmkrMUrneNVuiH6t0n7reTWtFgPQC6z1zKSiheaqfxngf1NO65+LuQ+F1
0ePke0+UW/nbj2IjMNUGxwTQX8AhzQ0jdrr30n81ztfXPhp9nBpm52PQcvt+5S8uKUtQ+WA0miORty5sxcW231C4tcfBcnmDM1Ial1NBGNTQGhkbDJJa1x6D
nyC6tUc+CkIucsR5ZpYliVRRYhhNbTyeHJHK6PxP2Q9hb9SlKbEKWmr5qmY/0fD6fwI2t56nDcj1IsB/EoGaOf2OSonp3RtLHR08Dx5nyOFrke4/BTGWMK/S
scdLWMDvCiAkc1xaXG/kO3Iiy3cKMcs9d0+m2uCg+/JMZXy3NLDLiNdqgFQ/xZSzd1+TY2jrZth9amKirDoRBHEI4r2aAeQ7X67jc9VweKy10mN19AcSrX0V
M+JjIzMbNBbvuFO5UgdHgMdKSddPLLEXE33Dzbf3WK1ZV4zZJnH1ektpk7LH3ZZGXKz9FZQr5AGzHxWzMik3Oi+guHxITa2tirY4KmF58OQG+rmC3mD+aghM
W0mIuYSIWU7KVh9C4fiCfioB+KXp2YTCXur6s6Y2M3LGG4fIewA+srTdSsW7yakK3dJQXc0uIvGyHLWHxw0eHSy1VS0up5ahobG5t93Wve2/pded8y5or82V
/tdfIHOaNLGMFmsbfkB+Kt75SOGx4fh2XAxgDmvkYXW3tpbYe5UWvYdN09VdKnFcs7U9NHTTcECEIXXIBCEIAQhCAEIQgLD4G4aKzOoqX/1VJA+Q3bcEnYBe
zcAw9mGYfSwlgEjv6RIAeb3flt9S8tfJlw9lXjNe95JaXRNczuAS4r1S13i1MjjsdLR9a8d1We67b6PUaCO2lP2YZw2ox2khG8dNG+pd7z5W/iudzvUSSywC
OmdU09NURumYxwF+Z5nYeYNF+invE9nq8UeDd4jjaD8CQtfBKcu9rEo8ZskDXOYepLzb7lyYm5OKmtr8lRcR8VxVuK4PitVUGaopJmS0sERtDABvoaPhYuO5
v05L0TlCqhzHgjcUpneJFUUviMcDe4cOp78x8FSuYMlYpxKxE0+BU7ThtA4NqK+V2iJ8g38Nh+kQeduS6rhbPifDDE3YNjrY/wBB1z3RxzRSBwpZnbXPK0bi
fgSD1KnV1RlSnDujzet0WFurXYks91seWsLxA3LXVDhTxhvPU/YH7z8FU2Wamoy/WllIf1lKWwSxv+ZMwk+GSegI5O+i4Eciu24xZdxDPOO/ovDmtfHh8bZJ
B4oY5tQRdtr8y0C/9oKsGYpieHV7YqumFJjlAAyakqBaKrhPzm+rHbWI+afcraOrNP3d2Y9BVLTx+WXkuJvEbBaXDzMZHsrmaWHDCP6S555MDDsf4ht1uudq
ZcazA8y1+Iz4dSO+bh2GymNrQeWuUWc897ED0XLZBxTD67EpsRxKSN2OC8fhVW/skd/6tgPP+I3urJGYWc4HSyNvtc6WuHe1rLXsgqJYijU1/VLbHsTwjk3v
xHJjBX4bV1lRFGbz0NRO+aOdl9wNRJa6x2IPNSmK57xrGKNwocCjp2fOZ7VWWmItz0gEN+JXWtdEMI/S81PTG142RuZs6S+xPfYn6lyjpaRwLnxGnDrkPgJu
D1BBO+9u3NY1LOG1yjQr6lqaI7FI6rIeO0OK5bghovEilph4U9NPYSxSD5wcPXnfrddVTRXNmbjqRuvPOZaaDC6oYxVQOniY0MnMFyZGXs14sRcg2BB6FYKT
MOBTE6cExJjxveOKRp+w3Vvo3Z9yZ67R9S+epPbyi2uJmE+1R0mKsqY6Oaia8a6gXjcw2u0jsSAe91yOU81OniNKaaOJrZHSjSXNEgtbUAd+nw2UBUYhlyv8
PxpcUonR7tNRI+QNPezwQstNSHFw1uHYtQ1mgXjZVMMLwf3XsO3xC2vpouvbLuaOs00NTNzxhli1UmGVmGtOINNNFC9swmjldeN4+a4XuCb9CDdWTlerrKnD
aeSsDdbhcODdDtB+bqA2BItcDZULhEmK4VVGoxHAoWOgGoVFVUSVMY7OBbq0j1tt6K06DMeaauhinosOwSop3gOZUQ17jGe2+n4WWm9K4x2pmx02j6aLblkn
a/O1eMbq6TCKOnrqbDmNFWZXuY6WRwv4UZGwcG2JJ2uQPVOg4knGqv2fLuHOrXsbqnqK4vgggd/iztqc8dQBYd1yeSq4HBqNk5Lq2s1TzyX/AMM9xc7ftfy/
ALdp8dfRROlnqXQRyPF2bAvt0HbfYlc+csNxS5ORb1O1SkkzsKahzRiLfHqsYpqGPkWUNGHMZ75JSb/UE/LT8TqcwT00eJmuo6NrRVPlgjH6xw1MY0tAIsNz
fuB1Vd5l4rT4bTOkZMKuaR7YqembIA3UeVz+yNyfQFLw4qs6+yup6CpwGWWaR1RLJUxzanvcSSSQ63pboAFlpptmnOfY2+n2W6ie9t4ReXjPidYtI+C03yPv
ext3XGz4VxNmcHMdlVx25+0N/Fa8uG8VWDzQZRee4rZmfeFkdEvZ6RNI7uSV2gX+zdaskjgxxAN/cuEe3ifTkF2H5UkHKzcUkBJ/0VpYlmDPmHUUlRX4LluC
nYLvkONvsPd5LnoNu6n6eXtByS5YmfYavCcT/T9FC2riMDYaqEyaXANJLXtud9nG4v2XJU/EykqKeIwB8haCSTbSHb+Yi+5HYrLTYdnHNv8AzvT4NRYxHMLR
vqqx0TW2O/hs0kBotYOO5tc80pyPnComdLUZCw+qkt89tfESfi5l1kelhJff3OHqNCtTL5I8ZGUuPVeZ5Y6Gglkjp9hPWM30N6hp5F7j2+buSrrynTx4fhUF
NTRtggjHljb+Pc9bncqscPwbOdCY3OyI0Bo2YMWhaPq0rqIMezpDGGHIJYALbYzB+Sr8G1bYI3dLpYaeP7liicskDzuB07rL41m6r3HdVnhmfMx4pLVU1Jkw
1VTTP8OeKDGaZzo3DmCDYiykHZnzowEN4fzOB5asXpwrKqeTazF9md0XWN2cjzCXWDzNiFX0Obs7yN/8g42fx43ED/sLTxTN2exQVTIMlMhqHRPEcjcZhdpd
pNnW072O6l0zGUlk7HMWeaDK2iKSQVOKTu0U2GwkGWZ3+60cy47BaOQs01+NDGoMUkidW0lbbTBsxsbmNcxo7geYXO5tf0VP8PqXDQ2KtgngbXOj8OsNTEfH
8cW1eI4+Yku3sVI4Jj+JYXm/HBlrBZc0Quip21MkVUyARSt8Tq/mSHA7chzWvDMrHUkcWnWTuv2tYRfDakuJt5gOYWVtY0usRd3VVjT5tzmbk8P6g/w4vT7r
M7OmdmC0fDaoefXGaf8AJZvgn+x2W0WOJxpJLbOTWzljLkgKtRnbPrztw3ePfjUH91PGZuIDxtkOnjv/AIzHI9vqjR1T8YJSRY5qdYa4bjunRyvbY6Tysq7Z
i3ESVlxlLB43D/G404/dFZZ24vxDtc5YwFh7/ph5/wDxahVT84JeDvpDsD3TGu1RFvQG64dmK8QLOIy1gfrbFpPxjWN+N5/jIccsYKR6Yy7f/wCWo+GQ4O7D
/DGi+3RYrEgan7jquDkx/Ph3OVMMd6R42CftjWu/NGfIyR/IJko7sxuE/e1PgmRlFjxy6C5odcHqnt1tZckfUq1Zm/Oo3dw6qHn9zF6c/fZZRnPOr+fDqsJ9
cXpwFdUTDaLL8TUb81kjlFuarWPNud3fM4dTg934zAB9gKeM18Q7+Xh9AR+9jkV/9hHVNEcMsR8msGxB+KRkgAvfZcCcycRdBtkClPp+no/7i1X5m4jsAb/N
3TOB6jHYzb/UVfhmxwWZzGrWACtV0rhIAXX9FXcma+IgH/kFQt3tb9ON/wD5axzZyz1Af1mR6Z3rHjcf4sCh0zRKwWQJPDs0EXG6eawvb2d3VXs4gZghcHT5
GxUu+l7NVU8o/wBsJXcU5IyfaMpZmpv+xNk/2XlV+KxFsIs51S4GzbEeqaZmv0EG/K6rGXjNhcLT42F5hh2+lhEqTD+N2VXkeLWVlP1IqMPmZb3+VQ67F4LY
RZ0lQG3F+Trpr6sBwAHm6OVaz8bMqblmLPcL9KSU/wC6m/z15TlcNOIzuNrAMoJ3fcxU2TfgnCLHlqXNLRe496DVnUq3dxkwMktbSY1UH6Jhwmc39xLQm/zs
QMGqHLWaKht7f+K3N+8qfis9EcFqCpaxpaA0X7LWmqdO527KvP53awuvHkbM8nvoQ373LX/nRxAyF38gc0u/7Mzb/WWT4pkYSLGdVPDmki1uae+oLowBzHNV
q7idiT9zkPNRv2o2f3krOJmMytc6Ph5mo3NrmniH3vT4ZsnKLIE1wO45IMz3nS93ld0HNVseIuYBueHWaD2/Vwj/APGJh4i5icQ4cOMzbdxD/fUfDP0TlFjm
qDHuceXLYpoqWyuB3AHdVvFn3MM2zuHeYxvex8Af76ytzjmx7v1HDvFGk8zU1tPEP9oqnwzGUWW2Vo3JAHqsMsxbI539ke5cOMw51c0XydRxj/rcbj/BhTZM
bzeTtlnDP/41f/8AFqVTMZRK59zHW5fwKKtpp4aeKKoY2qfNGZAyJ5067Ajk4tJ9LrmcVzxmHAHhtTR4fW3bceHJJA547jUHNWhmrFc34pg9dR1GWcN9mmhf
HLfFdgwtIJvo2sq7yxnLEa/LtH7TreQ3w5Gyt1Nkc06SWg8wbXuO6u6ZKKbwcPqWpt08lKt8HX5v42x4thdLhOFyV2B4pJKH1TnM0yU8Tdw5rxdrg52kbHcB
wNl3eQM+uzlgsc87RHidM40tdCwbNmbzcB+y4EOHo70VLYpSRYpTukhIjlY7UYHm97c9J6j0O/vU1w1djODYxi+JYZl+txihrYIYPGppI2NMkZcCRrcNWxAu
NtlZ1xnDEUa/T9ddfqMT7YPQDK79U4g3eOiHS3BLjZ3pyKryPNOYKexdkfHA7rokp3H/AOotHEeK9ThcGutylj9Iy4Gp8UZ5m1hZ+5J2sFq/BJnp5SjFZfYs
+XEIadjZJpo4oxsXyPDWg9rnZYXVQljEkbmyRu3D2OBB+IVM4lg+J55x1uJ4zgzH4XHT+DTYRVv1lri67pX2OkPIsLAkgdeij4MutwWrccCmqMo15B0+FIX0
kju0sLrjSe45J8Ue2eTiy6tXXbtxx7L61kwh2nUR0Ca+ZzQ1+povzB6KnYeN9bTvZghy9JNmmPy1MTpRFRMaNhN4pudLr7AC6zu4iZ2w2Gaqmy1huMUbBeT9
B4gXzNH8LxcjvZVdE08PB0Pr9NwtxbrKo3AJBJ6dCnyVLHAtdzPIqs8HznmrNNHHW4VlOlqqY2a57cdgJYezgG3afQgFbb8Uz4dxk2gYe0mON/Bil6aZs74S
WUzvhKXMLANR0226LDGC68Mps4HYnouPixDPzjq/kphAv0ON3+6NOlqc/vc1xy1gcdvm6sbd+Eaj6axonclwdfPUewQzTTPYyJrC8k8mgC5P1Knc65yrs1YZ
A7AcHrahoqIqmCtqQ2CF+h4cLaiCQRfe3VdpJV8QZ4jH/J7L2kggh+MPcCLdR4SrHBsdxTKWM1GXcVigw6LxCaFkVR41OGnfwdTgNx9G43GwOy2YafZHd3OT
1C2xVf0+z7nd1WPuafNye25jkIdb0t6LXjxSOZnjM8r6dpL2j6Q+jb422UTWYhBM8xyU0jDye+J+hg9+oFcTmjiAzLszKTBqaPEcUnGgw1U3ljZbcuIFh95U
VadzeEeKjGUntj3LCw2okrq7dzgfnavt/NbFNSV+Wa+tnw6F2JYVUyOqpqJzwJYJDu90Tjs4E7ljiLEmx3sqywninHTtbHiBGAVNxqa5n6t38MjQb/Gx9FLS
Z5xbN1sBytA/Epas6ZqqXVBE2P6Ya8jdxbcXANrn0UfTWRltS4Oho43VW/ammXLhVbBimF09bAS+OpibMzVcEtIvuOllV3E5jKbONDiWKQyGigpjFTVN7wxP
cfOZCN2uIDQHcrAhddR0fECKljhZl/AKcRgNjZ+lJNmgWA/q+VrfUoXMOGZ70zurKPLlPH4ZvqrpC1otuTdvZWronCR7bU1R1VHxylhnJYlic0lOGNIZARs2
HZrh7xzXN4pKIIYxqALjcgctlytdguZquonmwsU+G0bnm09M98cMvq1rrXHrYX6KOpRmahHg102G1LN9L5KkB23Ty8116tJtWUzwV3TrINqLyT9fUsoqCR5c
fHn8oYDu1h5n42XOZbqGfyhjmijfVNnkETYoGXdKQ3fSepWrPT1eP1wZV1onOr/oeHN1uf03te/QcwFdPBTh02Ggkxqsg9kJJipmEC8MQ2cdvpOPboPVbFs4
6apyfctp65aLNs1z4OVx3BsyOZUzU2H0bNgIYXSl0kUY+gDbTqJ5nry6KIyvNibMNYTR+z1Mji6aesJa5z772Y3oLWvdX3UxU3jGKlpGSNLg3XONTnD3dPgo
PM2DQRYvUMloGNiD7gsGl7ewv8ey50dZKcdskR9fqI5kmUxiNJiGFYlW188EdVT1hDnGmJLo9LdN9J5jrtuFOYMyMOxF8ThJFLLHUsN+Yezcj4tP1rsX4JE3
X4DnODN3RPtrae47hcQKT+S+MT0t7UTw1sTrbNZI4ujPuD/EZ6Xas6u+SLi+6Mn1M9VS658tcnQYvUMwvLRu0uLv1haPpuPlY367fWtHJ2AzUzH4rKPEq2TB
9Q+3W1i1v7oGwHopc4Ucax6kpr3pqZrXuF/p2s36hc/ELuMt4VFFHiVPazdbhbsCwLHS3CHPdnb6VpFCv5ZLllLfKgoBPkujqYmjRT1bLu62c0j715fXrT5S
bBDwwjDyA95p9id7hxB+5eS17Hprbo/yU13/AC5/YEIQuqc8EIQgBCEIAQhCAuv5L2INp8z10BB1PiLwegs1y9OOrWwVYb0fb7F4r4S5mZlbOlLUy7QygxPN
+QPVeuoqsYjRwTxN8dx0PaGm97bEfHdeQ6pVi7d7PT9PnupS9EqHmTGqiEkaamFr2W3PlJB+8LTpXOr5qihZWNjpNoaiqilaxz2tv+qiJ67nU/6PIXK0oKeT
Mlc0Mmlp6OHUH1UTbukPIxRW59nO6chvynvZsMw1jWPoqVoaAB7TJewHLS0cguV+VfudHCZImuDaKCgp2U9NQ07BHFTU7wWMA9BzPcnmbqOxXB4MTppYpmF7
XtLSGuLRuLHZYmVGD1khEUWGF9reRjm/isbqHDpJGwl0lHM/kIqhxafdv9ipHKeQ0msM18FwxlLFK6vifiFTK90ktVIwOLnHrtuNgPqXJ56yrQY1JE+ndJT1
EYPgzRvJdEewB6dxy5Lto6WrpXaoakVUf+Ln2db+Mb/Wss2IUVm0+IQ+DrNgKoeUnsH/AP5FeNjhLKI+OLjt8FEV2WK6nYRiWHNxKNtwKiBvmP72k7j4Gy6/
hpOcVwGn1XIhvHK95LfDDDbzC1xy5c9139blqER66Cd8LiD5L+Iw/WuCwQHBc1VeHvDWR15MwtsPGZ84fFtj/ZKvbL5a/wCDy3VOnxVfyQ8Hd5rxKI4Nh9JF
TmOFjPEYb3N9Thc+/n6bLgsdxeeiggghp2VEsrjoa92m1huSe1rfEhWBjUMfs0TpntjhipmufI42a0AG9z6Kv8EwIZpxSTEamR0DJxop2OdoEVODsSe7/nd7
ELV022zlrhHD0milq7lFrggaTBMz5uinpmPpaSlnux+oPfa46chddg3JuaqYxtpKzD6hjWixmpxq+Ok812EGBZeoQ1gIqdItqD3PH2LbMWAuFvZdIHUQPB+w
Lcd2OI9j3Gn0dWmWK1g5b9B51YwsnpsKlaRuRDJZR1RlGTzPqsIwqSQ8xE50TvgbLuWsw1zgIK2SA9A2pkj+xyy1NHMItsQqHNPLxGslb9dlTezb2plX+yVm
DEPoq2pw9wBtDXkzU5/tDdvvW9gGdKzCq6V7aXwqxzfEqqCmcPCqo/8AHRW21j0tqtY72K6LEsHrZWkwVFPLb6DWaCfgNlXOKw1cuIRVmCUTjUU7yJJGENil
b9INPe4HmG11mi4zWJHO1Oyj784OmxTMDaGVs2CTR1cNYTPHRm+llzd7mvBFhc/NI5lNqsfGNO8aZxfqFtcWw27tPW9+2646PFKeTE3YlTQyMjZdlVRSt0CO
RxGqx5NuRcX2uTyup6OhwXEqpggqXUVfKbmIOMMhPTUw7O99j71is08PHc4t+ihq1vr4YmLYW/EKYOp3xvlhe2aON5Lbub0Pa4JHPqrF4fYrRzYPE+nnnpoy
CDF41gHAkOFxzseo2XKR5JqJnhtSJq5g5xySHSfe1oAKs6jq8KwPBYHzUcdEA0BzX6WMaR2vZVSajt7nS6do7dIn8jWDbjxaFjm/rtQP7crnfeVvtxMWuJIw
0c7OBVfYnxSwKfWKGCbEpWi2mggMrR73bNH1rlcV4p1ETixkEGFMdteoeJpvgxtmg/E+5FS5eDpyvhHydln7MFViNdTZfoZpYBOzx62oiOlzIQSNLSORcRa/
YFRkuXp6bCW4nite+vqY4y2ihLBHFD5SBJbfU+30jy964TCc0VFRjNTWyGWrima2KQygB7fD+lYAANGoDT7/AFXdZnxttBlKKWSZrgdTYw5wDS51tDQT9/Za
eojdGyMI9jyervuld34ZKZJxipqMAw4izY3U0e3jFvTsF2dHXOhit7SYr9GSv396q7K2PVGD0dKyGCixWKFgjDaZ3hzHTbdofdrj6XC6+h4gR4rHM3DaOaok
idolbMBC6N/7Lm7uB+G/RbE4ecHq6bIyio+TqhiDyLMq5/eJnJstbNBGHCrnsBfecrknuxqvkNnQUUZ3tGS4n4uW9FhEkjC+olfNbfd53t6ABY0k2bLWEaGV
6aLFc2Zloal8jKxlS2upa2CUsmg1sGotcO5BvzHcFTz8/wBZgmIR4RjeKhs8kfi0lXs1lUwc225NkHUcjzHYcZkfD4KapxGNtQynxqF7hVtku4VTC4mOUHmD
Z1veCFHZ2iqIMw4LhjnxSzieOSN/PQ1ry5z/AEbpBBB5XWrByeocfB5CrUWVappLhstFueIZWktxiMjsJW7qAzBxLgoHyQQ1U+J1jG+I6loiHaW93u+awfxE
fFcbmXONHJTVIwr2empYgTPi8sbdDGg7+Fcbn947DpcrmcFw2PM0MbJYZaHLYdrjw9zi2Wud/jag87HoDuRztyXVVeOWeldm97YEHWYlWZixCpqoauFlZLIQ
+Sle6UNb+wXMbp+JN122Xs75hyVhkdFhv6G9lbd5hjc9jnOPMk7kk9yV32G4ThsNNG2Z9KyJrbR00bmMjYOg0gqJze/DI8HxDwTSNf7PJp0uBN9JtZTuTfYr
9PCvM8cmXAuN+JYvCYaaiqX17PnxMDPBaep8b5tvT53op08WMYwnEaCjxyFlCK+7aWpp5hLE99r6DdrS023BIIPdV9lzFcHwoQYKamKldFGwlgeAQ7SNrH6+
+6ms1YcyXEcIxsza6ePTSTA+Zsd3eSVo6XNmu+HZc75f6qjKOEzhV666y5KXCLAOenTHevLj+6T+SfFmx0p801VI0dGtfb7lEU+M0UcYaySVxHSKB35J8uNv
e0Nip6yS56xEffZZ2v2PTJIkHYzUTkhja3Sf4h96xvxKqtfwqoe+cD8VGy4lUlxAoZnO6eJIGNHv5lHtda4giOmp9upc+31AJtwGsG9+lasEWiqL9L1ICH4z
ireQjH+UqC4/YFGn2oHU+rjbf9mAH7SVjJeZG6sQmJ/ZB02+oJgYJtmL42GHw5qVo7Fjn/isZxTMDnXOIRMHQMpP/wDZQ0ughrXVEjvV9S4/kgMgY27pR/8A
EP8AzVicE0cWxlvz8VeD29nb+aZHjeI6bPxpxPfwWN+xRLY2Sf1dTMwd2VJ/HZK2iqS0mPE6z46H/goHBLDHcTa4acXil7a4tN/qcs38pcZjNy+GX+F7m/gV
CClrWtOqvDx/1lO3/gmOiqoxqBpZPe1zPxKjbkk6MZuxpguYKh3+Se1343SDPs4NpZamnd18VjgPr3XMmpxGLcUzZAP8XKD94ThjMjbmanq4T1sy4HxbdNpG
EdOc8SSbMxIHrYSb/bZZo8+VrG7VrnejmXH3FciMRo606XPje7r4zbfeAldSUkg1Mh0nvA4tH2FMInajrm8Qah7iHPppLftx/wD5FsNz3qaA6Gjd6taAuGdT
SgDTWVLbdC8H7wlayRrQHVTnm97PjaowkNh3bc/OkFxSMLf3HkBKc8avnUm3bxLj7lxDIRK06zE4+kVvxWSCnswt8ON3vDvzU4TK7TsznaCPd9I6/pJb8E4Z
5gab+zPHr41vwXFthkjkJaIW/u+G534rLolP/nLx6xUjQftKlRRGEdaM+OfcQ0h95nJTTnWvbyhhY3oXF34kLkJYqaMET1lQR1Ek4YPqbZaoOCFwEUbJ39NL
HSk+87qdqJ2o7R2fqpmz6iijd2JF/vTBxEqt9NRHIR0jgL/wXJxy08I/U0ErfRsGn7Sshq6mQANp5Q396RrbKME4R0cvEDFJCdJkH/ZQ371pSZsxufcTaTz0
uc0fddQkjpA4mSWCEd3yX+5Yn1YLrCtoAe7ml342QjakT0eP41uRWwA9i5232LKzMGOu/wDOqd5/jI/BczMZwWWraKx5aYAb/W5ZGCpLB/TICfSmafxUYJwv
R0bMfxomzvZ3OPK8/wDwWWHMeKtcbw0riO0g/EKFZFUyMaPa4rad9NKL/eoabMFQK2qoqBja6opiIpZJYhHFG4i4G13ONjfYD3qvHcx22wpjvnwjtZ8z4s3l
Tx/5uRixtzHib2kljvf4jVWtXiuY6ImqmqKWSMMJbTGkEQcRzANy4G3Im66WCvklooav2praeSJsodI0Ms0jb42KR2y5Rh0+rq1GdngdneTFsdy9V0kQdd4D
nNdZ4c0EEgtvZwNtx1FwqxdiNdTPvUYbcN2DqaMSN/0TZzfdYrqq7ijgtCTEaiSrdq0nw2AN+JcbLcpMey9iM8cVS72GaRhcxlY0MEjepY/drh7is21YxJGD
U6WnVNbnycT+k5qgNY+nNLS2BeC0Ne/f5ukbi/UlNytnivyDjzIqN7o8FrZdPs8gu1jndu1jb3j3BTeO5tw6mqpKHBMJZX1RaCD4Vza3O3QerrLnY8vZixGo
jnqqqmhY06hStcSAex0gD6lsRrjtw0Uo09WnW2pc+y5WcW3U9G+aWmgmEbC4tjN3GwubC3PbksWA1wzR4WaMVnpBA9mqigp5BIIe+kN+dIb2Lja3Idb1u79O
0ZtJDRTC2wY8tPxuFE/pmqy1Vvr6bCX0we69VBC/VBO3qSByd2cPitGembT2F+oQstr/AKbLnkzU+ScSU8EdDRQkDxXxh8gF+Qvtc9gPUqBzPj8+MSzVs0LB
Gz9XcNDg3s0u6k9lz7uJGAYjS00kEjAGtu6nmm8Pwyed28yfj0Wevx92aW00VC1seHxC8LY9IaT1eQNunM/WucoSg+UeFsUocSIytxOCqoKirqYnsMBZCGwG
5eDe2sm/K32qSypieGu0VDIp4HfObKJ2llhz5jYqWwjJlLU4JiPjVsLZXvitbeNr9RIBd+PRVlj2TqTBsdaJYB7JVyGF8Ze7THNzBte1nWI5c7d1sKMLvszg
mmv5Jxg3jJ19fneir820tTgE8eGTwSA1mOR/+csBuYQ0DTLfq5wIHQ3Vls4hy1kHixNq5G/tR0x0n3XAVT5eoHUc16Wjgu3ZoncRt7guixDNFdhNIw1dTQU7
Xu0RsjY975HHk1jRu53oFs/DtSij6FptPHTVJSZPTZ9xJ1W2lipK2SqlHkj1MbfuXG/laOpKgs+5ixjKuAPxuTGGSTxSxtdSRRamEOcAQHE6iRe9/sXIt4kH
KuIiHGMOiZUYhKfFtOXzsjuQ0Fo+a0AX03JvcndY+OlaavAsLw7Dpg7254mimDg5rWCziT02t9oWNQn80Y44ZwNTq9Q7lGvheDqY+JlTStJOPRtZfZ81BK0f
WW2Ci8yQTZ4p/a319DiQLdJdHHdjx0BsTv8Acqfw/Fs00zv6JXHEQDb9WySxPYuFwp2gzDTSzAYvQy4LXHY4hROLHN95Z5Xe4hdV6dReYnXWpaWJxFx5+PYa
+HCmYjVTyyj9XSRygu0jqXkamtHcn0Fys2CZBxLCnOqXCndUubuS19mC/Ievqdys0OBVn6WmxakxOfGBMQ+SegkAqfTVCfK4C3Jtua7PB8VwKuZoxGZ7JQ6x
qaeolaWu6+LC464z6i7T3CSkq+IopTChS3JYZC0mW8XqLSObSRsvcl4kuV2+UqjEMDls2Ki8Qi2q8guPqTRl7CHw6qbGZvDBtduIGxPfcqIrW0dNKIqOtxDE
6kmwgpasu/0n8mj1JWtKTs4OluhDksuozhiVBRSz1Iw+Cmjbqkllne1jG9ydKrLMOdv0nRS4njJbS4XH5qegdqb7Wb+WSQHfT+ywjsTuQFyubsw4fgrWTYrU
uxCWM6YsOEz5oYpOhN/6146bWHQdVHYLg+MZwxWPE8WmNOWnVTUzyP1J6PeTtqtyG9verwoSW6ZrSsdz2w7GeTCsxZ8xBr6176aCU3ZQxyFrmt7vcAdPuG/q
ph3BJjGt00lCXb7yOkl+9dxhmFR4TTuDMaeZHfOIDLE/UsxbWN5Y1c+rIyVSV8k8R4RtQogl2OVwrh1UYTGQ50RZpLfDji0tFxzsCL/FRmasczhl3KrqGjxY
PhpaciEtoWNeA0ci7Ud7DnZdyIa+Qn/nRsg/fhafuWCooK0v1F9LJcczG7f0WP5XN/fyYbtJXdHDR0+Xo/EwqHFG+cywsdCXdXOaHavh+K3Mew84hWTtLSJT
ZzHHmRYGy5fhRVyso63K9e+8+EuMlISSQ6ke4kAX56HEt9xau3zjjtHljDJ8Vn+bDA12hp80jrWaxvqTYfFcmzMbNiR4K2iVc3Vjk895nzBjkOeK2nwt8Agp
BE0+JEXXkLLm5B26XCxVGHY9jzg7E2U8YbHLGyGOmcyOVr7Xa5xJs02B9CAeilsr0E9ZVl8hjNZNK6pqnPFwZX7m3oNh8F2stHWXu91LK0EXFnCy9BmNSSxz
g9ZptBVXCLa5OZ4c08lLRNFXI+WtbI9shmbpe21tId66bb8jzXa4ZU+FW4iwN3e2Mg+8W/BadDhrqmvbompqaZjC2Lxi4xyAXPhv22aTuHc2nfuFkweth/SG
IveDCGQMEkU1tcLhclptz2IIcNiN1gliXKOykoxUSj/lZ4rCMJwrDgCZRVSOBHIAXP8AvLzOu740ZzjzpnmtqaVxNDC4xQ35H9ogepH2LhF7fR1uqiMX3PJa
qastbXYEIQt01QQhCAEIQgBCEIBWuLXBzTZwNwV6W4IZ3o8wYfDheJYh7JHA0mRkd/Hlb/imEfNvuS7nbYb7jzQs1HWT4fUsnp5HRSsN2uabEFaeq0y1MNvZ
m3ptQ9PLPg99VGZ2T4c6kwd1PTRRN8OGCGNzWxjoLW6eq46nyvXTS6qyabU83fo5u9dRKoHAeOWLQsZBiFbViMc5IXXJPqCu2wzilhVXM1px+pL3C5EsgaPt
C8zLQ3VPseghq6rOUy3osn0wiJEbGtJt4ks5c8e4NXQOwdksFFHDTTSCHS7x5AWl1uwO+6p+PiDS1ZbDHjDp3Hk1taPwKWtzXS0rQJ8Y8O42a/Er3+orWdFj
4aNj5Y4zkuiLCKiNxkjY8NvffZZayjjewNqXxMZ9ISPZZ3oQSvO1dxHwWF+ibHdRtcNEz3j7CuZrOK2X4muMUM1U79kx2v63KvHQ2z8P/wCGKWpqj3kj09Oc
ComuMeO0NK7qI6gNv/ZFwVwecqrDHR+2UmKQVtfTyNmibFGQ8ub7hbcXHxVFz8aY4ngUuEjwwP8ACOAJPwC16jjZVvjIhwunY79p7y5bUOmXLwa1usonFxb7
/sXrj2b6POFTDBHV+z4SxrC5uhxdO4AHew+aD06nnsF0OH5hy1g0DQxlTV1B+c8U7nE/XYLy2eMeNMYRDBSQEiwc1hNvtWpNxazLK0j2uNtxa7YgCs0elTSx
2NSnU6fTx2wR7Dg4k4fGLMpKo++FoP3rI7ibh4dd9JWttyPl+668WDiRmUcsXmHuDfySHiRmY/8Apio+z8lk/CX7Mv4lH0z2jPxPw6VhbNQVErTzL2Md9l1G
fyvwOR5dBT19K4czAAP9W9vsXj88Q8xn/wBLT/Z+SBxDzG3/ANKzfEN/JT+FP2V/EIPwz1TmbOET6BlLHVzwRVMrIZ6h9KWysiJOvTp2uRsLb7qwsD9inwak
ip6AQ0pYGxQSRGORjRsBbmD6Lw3ScScdhraaaorXVUUMrJTC9rbO0uB7ei9uZZzNSYrlxmN08zJWzxtMNvoudvz7jf3LhdU0c9PGL8M891C13TUvBzWZsiMw
rGKmtpK0x+0NbHNGY2yQy2FgHtPWxtseiqDFnzYbiU9JC5gYx/moamIywdw5n0mAjlY7clKcXeO0uW8wOwjCqeGrDI2+0OlcbB3Owt16qt80cR6/GC7GsMgF
Ox7WxzAgP8Mi9r+m/uW7otJqdkXYuGW0ls4P7/ylm0uZoqdjY6jDa+A2tqoMSkEY/suIIU1Q5mwaBhnZl2XGK0C4kr2umP1vdp+K86/zm4/p0+PFbt4QWeDi
xmOndeOphafSELpS6dN9sHY+oqfDyX9iuYsQzBG39I+30dMDtR4bTtAA7F1/9kKMbJhlNFJHR4dUUk5YXe11jPmN6uve5I6DqVU+D8V814nidNSRvjqXyyWE
TIQCfXsLc7lZ+I3EmWsqxhuHy64IPLUVDh/0iYfONugBuB6fWqrRWqSiy71NKh9i5O6wXHqGad0TvaDQD+teIy50tvoegvcnuSV1FFiWXaiojZNHUiFoIYJh
I9sYP7LTsF51ZxBxuIQiKpZC2L5rY4wB8Vss4o5hZrtUxHUb7wg29yyy6fOXorHVUr80T0dV02BuaZMOqZ6N5Nw+FpZ9beRWnhuN1DMUjbV1TqasDdFPi8Ft
h0jkB+c09Wu+BBXnc8Ssyluk4rJp7aGfksJz9j5a5pxF5a7YgsaQfsULp08d0TPV1S5SaZ6yjz9jNLUvp6+jbJNGBq/R8zLuH7TWyW2PvK3arizhsMeiposw
iw5eAT/sEgryvhvE6rlijp8YvXMjNo6i36xg6gkWuOXqLLpKHMeEYrLDDBLV+M97QWRTc233uDZwK059PlB5kv8A4Prtkd2SzcQ4hYXiFW6owz26GqhBa2d0
zIHN3uWkuNyD2tZc9ieYp8cxNlRW15xUCER+ywvJaRq1Wkks0AXG4Asbb3XZ4PlWCDC6WZlLFK1+5ETRpi3Ox229/XdcdxkqK3LWG0lZhlAQWPPi1fPQ3oHA
dLrTpdc7lCC5Zxo9QV1q3rBPhlBir6WbF8Rp6l4s9lJEx7aSC3I2IvI8ftHYdAu/wbF8mYZG101fSSz83PkjeST9S8lfztZjAt7TDb1hH5rG7ipmJ3/nUX/u
QunPpts+7R34a2mtYime0H8QcnssPaKRw7shJ+zStDFOI2VZoHxDztkaWkiif/dXjs8T8wE3NTEf80E9vFbMbQAKuMAf9UFRdKmvJf8AEa/TPSTMQyqA5ry0
sPNj6Z2/reyk6LFctMiZFS43PRwamukpmPd4b9Lg4CzgdO46WXl0cWcyAk+1RH3xBM/nUzBufHhv38EKZdLsl3aKPWaeS5j/AKPbjuKeCQA/86xO6gBpJ+5a
b+LuDvBDKlt+twd+3ReLzxTzARbx4f8A3QTf50cwXv7RDf8AyIUfhM/Zf8Qq9M9ku4pYO9tnV8MF+ZEMkp+xoTf5w8sym8+L1r/SOie0fcvGsvEzMErC01jW
X6siaCsH84mZByxacfV+SldJl7QfUa/TPa44gZHjaC+eqc7u+mlTXcTslRjySua08ycPeb/YvFf84uZP/W8/2fkj+cTMf/raY+8N/JT+Ey9lfxGHpntR/FzJ
hjIM7vf7C5Pi4sZLeBprYm25h9K4fgvFP842ZP8A1rN/ot/JOh4kZihk1/pAvPZ8bSPuUfhMv1D8Rh6Z7dHEvKdS20ddhpaO9gftCecdy1VeZlRRSf5KVv4F
eJjxQx17rvkpnn1gCzQcU8RjbaWhoJz+06Kx+wrG+k2eGZF1Crzk9nsxHBD5o64xO6eHORb7U9uKR6rQ40Hek4jePwXjeHjBiMAIZh9G0HmBqUizjbKBvhTL
92zEfgqfhly8F1rqH5PX/wClqlrSW1NBUAdBJo/NZ6bGanwi59OJP8nI0/ivIlPx4eyRuvCho66ZAT9y2JuPkbIwIMIfqvvrmt+Cq+nX9tpZayjvu/0etDjT
Z9pKdzfR5bb70NZC65DadjjzIdp+5eQTx7qD/wCigfTxz+Sb/P3Vj5uFsH+eKj8Nv9D66j9X+j2Myjc7dtS4egeCPtTxRvtY1Ul+wjaV4vqOPWMucPBpoo22
5Olcd1qS8bcan/rYIZP4pH/mp/C72Vevp9nt91C6JhvWvaO5jjFlrGSmh1eJjTWehmhZ+K8QScWa2Y3kwyif/EXn8UjeK1SwG2DYZv1MZKv+F3Ffr6fbPaU+
M4RFJpdj0JPriEbR/qpgxjAHAuGJ0T7ft4iD+K8Ys4tVrCCMJw0EdfDKU8Xa/wD9VYYP8yrfhdhH19J7Pp8ewOEEtr8Ka7uZYyfrJT5c34U67DjNIz+GeNv3
FeK38Wa9xJGG4c0nnaMrS/nMxkXs2kt2NOD+KLpVnsPqFXjJ7Vlzhl2BhEmK0bvT2gu+4rQbm3K0kpdJidPcfNu5zh9i8dDifjbfmmkb/DTj809nFfMMd9M8
Db9oArfhVnsj8Qq9M9oR52y6dLW4lS6ehFOSPuS1GfMuAf8ATw70ZTP/ACXjAcW8xh1/aICf8iPzT3cYMzO51MP/ALgKPwmz2PxCr0z2E7iBlyGUSCZxZaxA
onOIWOTiNleU6ZJpCO7qFwC8fO4uZld/51F/7kLVqeJeYqktJxAx2FrRsABVl0mXsq+oV+Ez2Y7iXlek2jmfYdGU0oUdlvEYc3ZxrcZwySaLCo4m0s/iMLTV
z2vqIO7dDSBcbm9uQXj7+cLMW18VmI7ED8l684IVMbOGuF1mIN9ifKHyya36TM97i7Ve/IjTv2sFzdfopaSrd3zwcvX62NtW1I7+Cge+zalzjRjm4u1A/wAN
+qqTN9FT4VjUcswqJMEfO6IYb4zvDppSSQ4Acw7fY8idlMZ44/ZSwWndSPxdtVUuIBZRjxPDH9nYAWI7qruNPFaimwuidg08VTLUSsma+N4c1hY0bkd/MNlz
9DotT8izFpP2jjaac6rYyXY7mLMFFRjTDE6OPfS2OMMtt9vxXGYjm+ifiEVNhUDJ2zyf0iglP6mYcy5ot5HD9tvWyrTLfFCsq8Wgp8bqI24ZK4CZ4BbZo3PU
87AJM68VZMWxiGTCYxDT0zXMZLK3zSAi17fRFtrL0i0Nintx/nweju1sZtRiuPJfmXscpMCwEPpqaeswsSHUWN/pdMeZEzeclr/OG9uYI3XU0masJqY2Sxtm
ewi4cIiQ4dxYryRRcV8w4fXe1w1ETJCA14EflkA5Bwvv7+a7nAuJlJjcdoKqHLuKlxJhmbqpJj1IP0HH8N7qlugtis9zLRrIQ+19j0LiWaMJkpdqepJ5Atgd
96rvFsUjzI+arjkn9hafBpW6iy7vpv29RYeg9VO5aynTZnZHFUcWMuZaq3nanzHhc9K138MzXOid8HfALRzVw7xjhjBBhuJ1WH4xhzvLR47glS2poaobkBrw
bseLm7HWO1xcbrSt01lVe+Jp9T1jlXtpZx8mD1tRVUMDpmSMqp2wj9WA8tNy437gAq6KCjZSUzIII/DjY0NEbeZtsqxwqpZLnDB3M+Z4kjBqP0vD2t9qs91b
HQsM8krmMZzANvtXH1E5ywmealZO1Le8nTw1DY8EFPpOqdxfuOWnZu3v1LkeJcsUmX3PllJqpXwxtZexfLrbYj1sPha65XPHENz8GdJhuM4fh8j2fq2h7qiq
mA5CKJgOgf8AWSlo52uqg/Tb6V36RzFiMjXhp0RGd0kzrjkCeV/Tus1HT7ZYk+P2NujTvKnJ4SLcxetpKqonpsGpfbpoifGqqiZ/s1P/ABEHzu/db8bKJfm2
LLzJYcHjOIY49nhy4lUi4iB+cG72jb+63zHqVSePcX8Urmilw1rMNw1g0sgYNyPUj/v6qIj4i4zDG2ON8EbGizQ2EC32r0UenW93g9DLVxm/uzg9A5NwqgxL
HhLWSVFVVRwTVNTUVEYDZH+UNAsTZo1HZa2O4tSYjVQMwyha80t4he5iZvc8yRz3sAVX/C3NuOY/jb6aPXJO6N0X6qn8jI3DzOLgdiC0WFje55W3shmSY6d4
hp21VHK0kAse4lvvB2+tc7UJaa3bY+TBb1CiuSTXBH+wzVrb4ljdZGy+9LhsHhs+JO5+xZ48vZVc13jMr5XWteaLWftcq24kY3mrKGKx0rsVjkhcC6OaDRd4
/ebuWn8lxw4i5iDgTichsb2LW2P2LqVaOy2CnFrk3FrqMZjEvM4XQYbKJsBxCtw+ZosGyMLoj723J+ohTsfEiVohbmHAafFDFyrIgHk/XZwXnf8AnPzCTvVs
P+aCR3E7H3/OqIj/AJoK76fJ98FZaqmXhnpen4q5QomvfT4BdzySYzSkm/Xc3ChMc4oV+Y2+yUEDcKo3CxvEdR+DNz9ioFnEfGmcn0/xhCzs4p49HbTLTj1E
I/NVXTXF5RRainzkvHLuDYFBMKyu9ur622nx5KcktHZg5NHu39V3uH4tl+kgDYqWqLx1fTjf1N15UPFzMpFhVxAdhF/xWI8UswOvrqI335hzD+apPpts+7Nt
a+mPCTPWZzRl2N5dUCRpPPXTsIWI5vymNxIy/rTBeWqPividK0+JR0NQ699ToyD96lKTjZVM1e04VBJfl4by231ha8ulWeDIuo1fwem6XMuU6l1hV0zT2e0s
/JSAqsEke0wYlTMB6NqiP95eZ6LjdRef2nCZGX5eG5rvrvZbdLxgwGVxdNRywEH/ABIcSPgVrS6ZannaZ462l/3F8Yi2LLmLYfmOhro6mahk1TQCcPc+E7SM
HU3bv72hZM411RxMx1stJUGPAKOwo3CwEzus9u25DR2ueqpKLizlOV4a+MsaTuX0xsPsUrhvFHKEF9Vcxg6DS5tlH0U4yU3B5X7GrKOmst+ZyWf5Ldw/A5sM
aWQ15jHUeC1Shjq3tA/SOnufCb+apObi1l4bQ445nYNe+32hRuIcY8LpWAwY5VTOIJ0wgu+B7I9LdN/lf/w3PqKl/ei9nU9Qx934jK1vVzLDbr02VKccuMjY
GfobCKiY4myMwTVzH6XNidziNh5u4v8AN6c1WmY+M2PYvG6Ckrqqkp3Ah2qS7nD4ctv/AMq4Fzi9xc4lzibkk3JXX0nTtklZb/8ADl6nX747K/8A6IhCF3zi
ghCEAIQhACEIQAhCEAIQhACOaEIBLDslsOwQhAA2QhCAEIQgBCEIAQhCAEIQgBW3w24uuyrkPF8NqS6U07mvo287l9xp9ADc+49NlUiFguphfHZYsorKKksM
z11bPiVZPV1L/EqJnl73dyVsYPjdVglQZKdzXNeNMkMg1RyN7OHVaCFmwsY8FicnqMBxF4eaeqwh9rubTATRE/uhxBb9ZWq44RTvJY2rrgC0jxC2FvqDbUfu
UahRt/cHQYdnOqwWnljwykpKCSQFpqGMLpgD01OJXPoQpSS5QBCEKQCEIQApzJD4o814YZ7+H4ttr8yCBy9bKDSte6Nwc0lrmm4I6FUnHdFx9lZLKaPX9Dmu
jwWvNPPWMp45mtiazXZ1haxHqDvt7uq3ZMy4JiTXUuMVdJE2ZpaXvLRcciS3YOG59V5AxnGanHa91XVPLpSABubNA7du60XEvtq81v2t155dGi8Nzwznx0fZ
uRP59wSmy7m/E6GiniqKJkmunkhkEjTG4am7jbYG1uigEAAcgB7kL0UU4xSbydFcIEIQrEghCEAIQhACEIQAhCEAIQhACEIQAhCEAIQhACEIQAhCEAIQhACE
IQAhCEAIQhACEIQAhCEAKQr8w4pilJTUtXiFTUU1NG2KGF8h0RsHIBvLZR6FDSfcByQhCkAhCEAIQhATOEZwxfBIxFS1r/Z+Xs8vnjt/CdlOR8S9bLVWA4bM
8m7nxMMV/WzdrrikLDOmuf5kCxqXipDBiOHzQ0L6VtNO2TeQvbp5EW9xKk83ccjmCokhjpJBhhBaYddvE9XenoqmQtZ6HTuSk49ijhFvODoKvOlZKzw6WKDD
4rbMgYBba3NQUsr5nl8j3SOP0nG5TELcjCMOIoyZyCEIVyC2OCvEzCMoObhmJUWhlTUa34gHbN2s3UOwPVXlxmxQYdwurccpKx0VU7TTNmj3L3Otodfva4v6
BeNVPOz1jcmVX5ckrnTYQ57HiCQaiwsN26XcwN+S4mo6ZC6+N8e+ef3NWdClNTRBSOMkjnucXvcSS5xuSe5KRCF2zaBCEIAQhCAEIQgBCEIAQhCAEXQhAF0I
QgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgB
CEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEI
AQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQh
CAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEIAQhCAE
IQgBCEIAQhCAEIQgBCEIAQhCAEIQgBCEID//2Q==
"""
MASK_B64 = """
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
"""


def S(v):
    return int(round(v * SKIN_SCALE))


def _recolor(img, mode):
    """把图里绿色的部分换色：red=录音中（红），gray=等待（灰），off=开关关闭（灰叶+木头变暗）"""
    hsv = np.asarray(img.convert("HSV")).astype(np.int16)
    h, s, v = hsv[..., 0], hsv[..., 1], hsv[..., 2]
    green = (h >= 50) & (h <= 130) & (s > 40)
    if mode == "red":
        h = np.where(green, (h - 92) % 256, h)
        s = np.where(green, np.minimum(255, s * 1.3 + 20), s)
        v = np.where(green, np.minimum(255, v * 1.35 + 15), v)
    elif mode == "gray":
        s = np.where(green, s * 0.1, s)
        v = np.where(green, v * 0.85, v)
    else:
        s = np.where(green, s * 0.08, s)
        v = np.where(v < 200, v * 0.8, v)            # 只把木头部分变暗，纸张底色不动
    ch = [Image.fromarray(x.clip(0, 255).astype(np.uint8)) for x in (h, s, v)]
    return Image.merge("HSV", ch).convert("RGB")


WIN_W, WIN_H = S(SKIN_W0), S(SKIN_H0)
_skin = Image.open(io.BytesIO(base64.b64decode("".join(SKIN_B64.split())))).convert("RGB")
_skin = _skin.resize((WIN_W, WIN_H), Image.LANCZOS)

root = ctk.CTk()
root.title(tr("语音"))
root.geometry(f"{WIN_W}x{WIN_H}+40+40")
root.resizable(False, False)
root.minsize(WIN_W, WIN_H)
root.maxsize(WIN_W, WIN_H)
root.attributes("-topmost", True)
try:
    root.attributes("-alpha", ALPHA)
except Exception:
    pass

canvas = tk.Canvas(root, width=WIN_W, height=WIN_H, highlightthickness=0, bd=0, bg="#2b2118")
canvas.pack()
_imgs = {"bg": ImageTk.PhotoImage(_skin)}      # 图片要一直保存着，否则会被回收
canvas.create_image(0, 0, image=_imgs["bg"], anchor="nw")

# 说话按钮（绿色药丸）：待机绿 / 录音红 / 忙碌灰
_px0, _py0, _px1, _py1 = [S(v) for v in SK["pill"]]
_pbox = (_px0 - S(12), _py0 - S(12), _px1 + S(12), _py1 + S(20))
_pcrop = _skin.crop(_pbox)
_imgs["pill_green"] = ImageTk.PhotoImage(_pcrop)
_imgs["pill_red"] = ImageTk.PhotoImage(_recolor(_pcrop, "red"))
_imgs["pill_gray"] = ImageTk.PhotoImage(_recolor(_pcrop, "gray"))
pill_item = canvas.create_image(_pbox[0], _pbox[1], image=_imgs["pill_green"], anchor="nw")
_tx, _ty = S(645), (_py0 + _py1) // 2
pill_shadow = canvas.create_text(_tx + 1, _ty + 1, text="", fill="#173b25", font=("Sans", F_PILL, "bold"))
pill_text = canvas.create_text(_tx, _ty, text="", fill="#f2fbe9", font=("Sans", F_PILL, "bold"))

# 自动粘贴开关（右下角）：开=绿叶，关=灰叶
_t0x, _t0y, _t1x, _t1y = [S(v) for v in SK["toggle"]]
_tbox = (_t0x - S(6), _t0y - S(6), _t1x + S(6), _t1y + S(6))
_tcrop = _skin.crop(_tbox)
_imgs["tg_on"] = ImageTk.PhotoImage(_tcrop)
_imgs["tg_off"] = ImageTk.PhotoImage(_recolor(_tcrop, "off"))
toggle_item = canvas.create_image(_tbox[0], _tbox[1], image=_imgs["tg_on"], anchor="nw")

# 最小化 / 关闭（画在木板顶部；没有系统标题栏，所以要自己画）
_wbtn = {}
for _name in ("min", "close"):
    _cx, _cy, _r = SK[_name]
    _r = max(8, S(_r))
    _c0 = (S(_cx), S(_cy))
    _oval = canvas.create_oval(_c0[0] - _r, _c0[1] - _r, _c0[0] + _r, _c0[1] + _r,
                               fill="#9a6a36", outline="#4d3114", width=2)
    _k = _r * 0.45
    if _name == "min":
        canvas.create_line(_c0[0] - _k, _c0[1] + _k * 0.5, _c0[0] + _k, _c0[1] + _k * 0.5,
                           fill="#f6e7c1", width=2, capstyle="round")
    else:
        canvas.create_line(_c0[0] - _k, _c0[1] - _k, _c0[0] + _k, _c0[1] + _k, fill="#f6e7c1", width=2, capstyle="round")
        canvas.create_line(_c0[0] - _k, _c0[1] + _k, _c0[0] + _k, _c0[1] - _k, fill="#f6e7c1", width=2, capstyle="round")
    _wbtn[_name] = (_oval, _c0, _r)

# 状态文字（纸张下方的空白处）
_sx0, _sy0, _sx1, _sy1 = [S(v) for v in SK["status"]]
status_item = canvas.create_text(_sx0, _sy0, text="", anchor="nw", width=_sx1 - _sx0,
                                 fill=INK_STATUS, font=("Sans", F_STATUS))


class SkinLabel:
    """状态文字：用法和普通标签一样（configure(text=...)）"""
    def __init__(self):
        self._t = ""

    def configure(self, text=None, **_):
        if text is not None:
            self._t = text
            canvas.itemconfigure(status_item, text=self._fit(text))

    @staticmethod
    def _fit(text):
        """状态栏只放得下两行：太长就截断（汉字算两个宽度）"""
        limit = 2 * (_sx1 - _sx0) / (F_STATUS * 0.75)
        used = 0
        for i, ch in enumerate(text):
            used += 2 if ord(ch) > 0x2e80 else 1
            if used > limit:
                return text[:max(0, i - 1)] + "…"
        return text

    def cget(self, key):
        return self._t if key == "text" else None


class SkinButton:
    """说话按钮：用法和普通按钮一样（configure(text=, state=, fg_color=, command=)）"""
    def __init__(self):
        self.text, self.state, self.color, self.command = "", "disabled", GRAY, None

    def configure(self, text=None, state=None, fg_color=None, command=None, **_):
        if text is not None:
            if SKIN_SCALE < 0.36 and UI == "en":        # 小窗口放不下长英文，用短的
                text = {"Tap to speak": "Speak", "Recognising…": "…", "Loading…": "…",
                        "Switching…": "…"}.get(text, text)
            self.text = text
        if state is not None:
            self.state = state
        if fg_color is not None:
            self.color = fg_color
        if command is not None:
            self.command = command
        key = {GREEN: "green", RED: "red"}.get(self.color, "gray")
        canvas.itemconfigure(pill_item, image=_imgs["pill_" + key])
        canvas.itemconfigure(pill_text, text=self.text)
        canvas.itemconfigure(pill_shadow, text=self.text)

    def invoke(self):
        if self.state == "normal" and self.command:
            self.command()


class SkinSwitch:
    """自动粘贴开关"""
    def __init__(self):
        self.on = True

    def _draw(self):
        canvas.itemconfigure(toggle_item, image=_imgs["tg_on" if self.on else "tg_off"])

    def select(self):
        self.on = True
        self._draw()

    def toggle(self):
        self.on = not self.on
        self._draw()

    def get(self):
        return 1 if self.on else 0


status, btn, sw = SkinLabel(), SkinButton(), SkinSwitch()
status.configure(text=tr("正在加载模型…"))
btn.configure(text=tr("加载中…"), state="disabled", fg_color=GRAY)

# 文字框：放在纸张上，颜色和纸一致
_bx0, _by0, _bx1, _by1 = [S(v) for v in SK["text"]]
box = ctk.CTkTextbox(canvas, width=_bx1 - _bx0, height=_by1 - _by0, font=("Sans", F_BOX),
                     corner_radius=0, border_width=0, fg_color=PARCH, bg_color=PARCH,
                     text_color=INK, wrap="word", activate_scrollbars=True,
                     scrollbar_button_color="#b08a55", scrollbar_button_hover_color="#8a6a3a")
canvas.create_window(_bx0, _by0, window=box, anchor="nw")
box._textbox.tag_config("draft", foreground=INK_DRAFT)
add_context_menu(box._textbox)


def _hit(x, y):
    """鼠标点在了哪个图上的按钮"""
    if _px0 <= x <= _px1 and _py0 <= y <= _py1:
        return "pill"
    for name in ("min", "close"):
        _o, c, r = _wbtn[name]
        if (x - c[0]) ** 2 + (y - c[1]) ** 2 <= (r + 2) ** 2:
            return name
    for name in ("gear", "broom"):
        cx, cy, r = SK[name]
        if (x - S(cx)) ** 2 + (y - S(cy)) ** 2 <= (S(r) + 2) ** 2:
            return name
    if _t0x <= x <= _t1x and _t0y <= y <= _t1y:
        return "toggle"
    return None


_drag = {}


def quit_app():
    try:
        root.destroy()
    except Exception:
        pass


def _on_press(e):
    h = _hit(e.x, e.y)
    if h == "pill":
        btn.invoke()
    elif h == "gear":
        open_settings()
    elif h == "broom":
        clear_all()
    elif h == "toggle":
        sw.toggle()
    elif h == "close":
        quit_app()
    elif h == "min":
        try:
            root.iconify()
        except Exception:
            pass
    else:                                   # 点在木框的其他地方：按住拖动整个窗口
        _drag["dx"], _drag["dy"] = e.x, e.y


def _on_drag(e):
    if _drag:
        root.geometry(f"+{e.x_root - _drag['dx']}+{e.y_root - _drag['dy']}")


def _on_motion(e):
    h = _hit(e.x, e.y)
    canvas.configure(cursor="hand2" if h and not (h == "pill" and btn.state != "normal") else "")
    for name, (oval, _c, _r) in _wbtn.items():
        canvas.itemconfigure(oval, fill="#c28a47" if h == name else "#9a6a36")


canvas.bind("<ButtonPress-1>", _on_press)
canvas.bind("<B1-Motion>", _on_drag)
canvas.bind("<ButtonRelease-1>", lambda e: _drag.clear())
canvas.bind("<Motion>", _on_motion)

# ---- 去掉系统标题栏，并把窗口裁成木框的形状（做法来自 Artocarpus 的 parchment_skin.py，MIT 许可）----
_MASK = Image.open(io.BytesIO(base64.b64decode("".join(MASK_B64.split())))).convert("L")
_MASK = _MASK.resize((WIN_W, WIN_H), Image.BILINEAR)
_mask_bits = np.packbits(np.asarray(_MASK) > 127, axis=1, bitorder="little").tobytes()


def _wm_windows(x11, dpy):
    """Tk 的 winfo_id() 是内容窗口；窗口管理器管理的是它外面的一层，所以要处理的窗口有两个"""
    import ctypes
    targets = [root.winfo_id()]
    try:
        x11.XQueryTree.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(ctypes.c_ulong),
                                   ctypes.POINTER(ctypes.c_ulong), ctypes.POINTER(ctypes.c_void_p),
                                   ctypes.POINTER(ctypes.c_uint)]
        x11.XFree.argtypes = [ctypes.c_void_p]
        rt, par, kids, n = ctypes.c_ulong(), ctypes.c_ulong(), ctypes.c_void_p(), ctypes.c_uint()
        if x11.XQueryTree(dpy, targets[0], ctypes.byref(rt), ctypes.byref(par), ctypes.byref(kids), ctypes.byref(n)):
            if kids.value:
                x11.XFree(kids)
            if par.value and par.value != rt.value:
                targets.append(par.value)
    except Exception:
        pass
    return targets


def remove_titlebar():
    """用 _MOTIF_WM_HINTS 去掉系统标题栏；窗口仍由窗口管理器管理，任务栏、Alt+Tab、键盘焦点都正常"""
    try:
        import ctypes, ctypes.util
        x11 = ctypes.CDLL(ctypes.util.find_library("X11") or "libX11.so.6")
        x11.XOpenDisplay.restype = ctypes.c_void_p
        x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
        x11.XInternAtom.restype = ctypes.c_ulong
        x11.XInternAtom.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int]
        x11.XChangeProperty.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong,
                                        ctypes.c_int, ctypes.c_int, ctypes.c_void_p, ctypes.c_int]
        x11.XFlush.argtypes = [ctypes.c_void_p]
        x11.XCloseDisplay.argtypes = [ctypes.c_void_p]
        dpy = x11.XOpenDisplay(None)
        if not dpy:
            return False
        atom = x11.XInternAtom(dpy, b"_MOTIF_WM_HINTS", 0)
        hints = (ctypes.c_ulong * 5)(2, 0, 0, 0, 0)       # 只设置「装饰」，0 = 不要
        for win in _wm_windows(x11, dpy):
            x11.XChangeProperty(dpy, win, atom, atom, 32, 0, ctypes.byref(hints), 5)
        x11.XFlush(dpy)
        x11.XCloseDisplay(dpy)
        return True
    except Exception:
        return False


def shape_window():
    """按木框的轮廓把窗口裁成不规则形状（X11 的 Shape 扩展；没有就什么都不做）"""
    try:
        import ctypes, ctypes.util
        if len(_mask_bits) != ((WIN_W + 7) // 8) * WIN_H:
            return False
        x11 = ctypes.CDLL(ctypes.util.find_library("X11") or "libX11.so.6")
        xext = ctypes.CDLL(ctypes.util.find_library("Xext") or "libXext.so.6")
        x11.XOpenDisplay.restype = ctypes.c_void_p
        x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
        x11.XCreateBitmapFromData.restype = ctypes.c_ulong
        x11.XCreateBitmapFromData.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_char_p,
                                              ctypes.c_uint, ctypes.c_uint]
        x11.XFreePixmap.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
        x11.XFlush.argtypes = [ctypes.c_void_p]
        x11.XCloseDisplay.argtypes = [ctypes.c_void_p]
        xext.XShapeCombineMask.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int, ctypes.c_int,
                                           ctypes.c_int, ctypes.c_ulong, ctypes.c_int]
        dpy = x11.XOpenDisplay(None)
        if not dpy:
            return False
        ok = False
        for win in _wm_windows(x11, dpy):
            pm = x11.XCreateBitmapFromData(dpy, win, _mask_bits, WIN_W, WIN_H)
            if pm:
                xext.XShapeCombineMask(dpy, win, 0, 0, 0, pm, 0)
                x11.XFreePixmap(dpy, pm)
                ok = True
        x11.XFlush(dpy)
        x11.XCloseDisplay(dpy)
        return ok
    except Exception:
        return False


root.update_idletasks()
remove_titlebar()
for _ms in (300, 900, 2200):                # 窗口显示出来之后再裁几次，保证窗口管理器那一层也被裁到
    root.after(_ms, lambda: (remove_titlebar(), shape_window()))


def ui_status(msg):
    root.after(0, lambda: status.configure(text=msg))


def load_models():
    global live_model, final_model, loaded_final
    if MODE != "cloud":
        if FINAL_MODEL != loaded_final:
            final_model = WhisperModel(FINAL_MODEL, device="cpu", compute_type="int8", cpu_threads=4)
            loaded_final = FINAL_MODEL
        if LIVE_PREVIEW and live_model is None:
            live_model = WhisperModel(LIVE_MODEL, device="cpu", compute_type="int8", cpu_threads=4)
    root.after(0, ready)


def ready():
    btn.configure(text=tr("点击说话"), state="normal", fg_color=GREEN)
    status.configure(text=tr("准备好了（{m}模式·{l}），点绿色按钮说话。").format(
        m=tr(MODE_NAMES[eff_mode()]), l=tr(LANG_NAMES[LANG])))


def poll_window():
    global last_win
    try:
        if root.focus_displayof() is None:
            out = subprocess.run(["xdotool", "getactivewindow"],
                                 capture_output=True, text=True).stdout.strip()
            if out:
                last_win = out
    except Exception:
        pass
    root.after(500, poll_window)


def callback(indata, n, t, s):
    frames.append(indata.copy())


def show_parts(done, draft):
    box.delete("1.0", "end")
    if done:
        box.insert("end", done, "final")
    if draft:
        box.insert("end", draft, "draft")
    box.see("end")


def worker_loop():
    """本地模式：边说边识别。说完一句（有停顿）就用正式模型识别一句；没说完的部分用小模型出灰字预览"""
    global cut
    last_prev = 0
    while recording:
        snap = list(frames)
        if not snap:
            time.sleep(0.2)
            continue
        tail = np.concatenate(snap).flatten()[cut:]
        sp = find_split(tail)
        if sp:
            seg = tail[:sp]
            if has_speech(seg):
                txt = recognize_local(seg, join_texts(committed))
                if txt:
                    committed.append(txt)
            cut += sp
            last_prev = 0
            done = join_texts(committed)
            root.after(0, lambda d=done: show_parts(d, ""))
            continue
        if use_preview() and len(tail) - last_prev >= SR:
            last_prev = len(tail)
            part = tail[-SR * 25:]
            if has_speech(part):
                segs, _ = live_model.transcribe(
                    part, language=(None if LANG in CANDS else LANG), beam_size=1, best_of=1,
                    temperature=0.0, condition_on_previous_text=False, vad_filter=True)
                txt = conv("".join(s.text for s in segs).strip())
                if recording and txt:
                    done = join_texts(committed)
                    root.after(0, lambda d=done, t=txt: show_parts(d, t))
            continue
        time.sleep(0.2)


def toggle():
    global recording, stream, frames, worker, cut, committed
    if not recording:
        if MODE == "cloud" and not have_any_key():
            status.configure(text=tr("云端模式要先点「⚙ 设置」填写密钥。"))
            return
        frames, cut, committed = [], 0, []
        stream = sd.InputStream(samplerate=SR, channels=1, dtype="float32", callback=callback)
        stream.start()
        recording = True
        btn.configure(text=tr("说完了"), fg_color=RED)
        box.delete("1.0", "end")
        if eff_mode() == "local":
            status.configure(text=tr("🔴 正在听…灰字是预览，说完一句会自动修正。") if use_preview()
                             else tr("🔴 正在听…说完一句会自动识别，说完请再点一下。"))
            worker = threading.Thread(target=worker_loop, daemon=True)
            worker.start()
        else:
            worker = None
            status.configure(text=tr("🔴 正在听…说完请再点一下（云端识别）。"))
    else:
        stream.stop(); stream.close()
        recording = False
        btn.configure(text=tr("识别中…"), state="disabled", fg_color=GRAY)
        status.configure(text=tr("正在识别…"))
        threading.Thread(target=final_pass, daemon=True).start()


def final_pass():
    global cloud_note
    cloud_note = ""
    if worker:
        worker.join()
    if not frames:
        root.after(0, lambda: finish(""))
        return
    audio = np.concatenate(frames).flatten()
    mode = eff_mode()
    try:
        if mode in ("cloud", "auto"):
            try:
                text = recognize_cloud(audio)
            except Exception as e:
                if mode == "cloud":
                    raise
                cloud_note = tr("云端都失败，已改用本地：") + why(e)[:60]
                ui_status(tr("云端不可用，改用本地识别…"))
                text = recognize_local(audio) if has_speech(audio) else ""
        else:
            tail = audio[cut:]
            last = recognize_local(tail, join_texts(committed)) if has_speech(tail) else ""
            text = join_texts(committed + [last])
    except Exception as e:
        ui_status(tr("识别失败：") + why(e))
        root.after(0, lambda: finish("", err=True))
        return
    root.after(0, lambda: finish(text.strip()))


def clear_all():
    """清空小窗口；并把刚才自动粘贴出去的字，在原窗口里用退格键删掉"""
    global pasted_win, pasted_len
    if recording:
        return
    box.delete("1.0", "end")
    msg = tr("🗑 已清空，可以重新说话。")
    if pasted_win and pasted_len > 0:
        try:
            subprocess.run(["xdotool", "windowactivate", "--sync", pasted_win])
            time.sleep(0.2)
            subprocess.run(["xdotool", "key", "--clearmodifiers"] + ["BackSpace"] * min(pasted_len, 2000))
            msg = tr("🗑 已删除刚才粘贴的文字，可以重新说话。")
        except Exception:
            pass
    pasted_win, pasted_len = None, 0
    status.configure(text=msg)


def finish(text, err=False):
    global pasted_win, pasted_len
    btn.configure(text=tr("点击说话"), state="normal", fg_color=GREEN)
    if not text:
        if not err:
            status.configure(text=tr("没听清，请再点一次说话。"))
        return
    show_parts(text, "")
    try:
        subprocess.run(["xclip", "-selection", "clipboard"], input=text.encode())
    except Exception:
        pass
    msg = tr("✅ 已复制，按 Ctrl+V 可粘贴。")
    if sw.get() == 1 and last_win:
        try:
            subprocess.run(["xdotool", "windowactivate", "--sync", last_win])
            time.sleep(0.2)
            subprocess.run(["xdotool", "key", "--clearmodifiers", "ctrl+v"])
            msg = tr("✅ 已粘贴到刚才的窗口，也已复制。")
            pasted_win, pasted_len = last_win, len(text)
        except Exception:
            pass
    if cloud_note:
        msg += f"（{cloud_note}）" if UI == "zh" else f" ({cloud_note})"
    status.configure(text=msg)


def restart():
    os.execv(sys.executable, [sys.executable, os.path.abspath(__file__)])


def apply_settings(mode, provider, keys, level, preview, hint, lang, digits, ui="zh", places=True,
                   rules="", size="中"):
    global MODE, PROVIDER, KEYS, cur_level, FINAL_MODEL, BEAM_SIZE, LIVE_PREVIEW, HINT_WORDS
    global LANG, DIGITS, UI_SAVED, PLACES_FIX, RULES, SIZE_SAVED
    MODE, PROVIDER, KEYS, cur_level = mode, provider, keys, level
    LANG, DIGITS, UI_SAVED, PLACES_FIX, RULES, SIZE_SAVED = lang, digits, ui, places, rules, size
    FINAL_MODEL, BEAM_SIZE = LEVELS[level]
    LIVE_PREVIEW, HINT_WORDS = preview, hint
    save_conf()
    if ui != UI or size != SIZE_NAME:   # 界面语言或窗口大小改了：自动重启一次让它生效
        status.configure(text=tr("正在重启以切换界面语言…") if ui != UI else tr("正在重启以改变窗口大小…"))
        root.after(700, restart)
        return
    need = MODE != "cloud" and (FINAL_MODEL != loaded_final or (LIVE_PREVIEW and live_model is None))
    if need:
        btn.configure(text=tr("切换中…"), state="disabled", fg_color=GRAY)
        status.configure(text=tr("正在加载本地模型…第一次用要下载，请稍等。"))
        threading.Thread(target=load_models, daemon=True).start()
    else:
        msg = tr("已保存（{m}模式）。").format(m=tr(MODE_NAMES[eff_mode()]))
        if MODE != "local" and not have_any_key():
            msg += tr("还没填密钥，暂按本地运行。")
        status.configure(text=msg)


settings_win = None


def open_settings():
    """打开设置窗口；万一中途出错，把半成品窗口关掉并提示，不让程序卡死"""
    global settings_win
    if recording:
        return
    if settings_win is not None:
        try:
            if settings_win.winfo_exists():
                settings_win.lift()
                return
        except Exception:
            pass
    try:
        _open_settings()
    except Exception as e:
        try:
            settings_win.destroy()
        except Exception:
            pass
        settings_win = None
        status.configure(text=tr("设置窗口出错：") + str(e)[:80])


def _open_settings():
    global settings_win
    win = ctk.CTkToplevel(root)
    settings_win = win
    win.title(tr("设置"))
    h = max(400, min(780, win.winfo_screenheight() - 110))      # 不能比屏幕还高，否则「保存」按钮会跑到屏幕外面
    win.geometry(f"360x{h}+60+5")
    win.attributes("-topmost", True)
    win.after(150, win.lift)
    mdesc = {"local": tr("完全离线，免费不限量，声音不上传，速度取决于你的电脑。"),
             "auto": tr("先用首选云端，失败换另一个云端，都失败才用本地。至少填一个密钥。"),
             "cloud": tr("只用云端（首选失败会换另一个），必须联网，声音会上传给服务商。")}
    ldesc = {"快": tr("base 模型：最快，准确度一般。"),
             "标准": tr("small 模型：更准，慢约 3 倍（第一次要下载约 460MB）。"),
             "高": tr("medium 模型：最准也最慢（第一次要下载约 1.5GB）。")}
    gdesc = {"zh": tr("只听华语（普通话）。"),
             "ms": tr("只听马来文，已内置地址词库。本地小模型的马来文数字容易写错，建议用云端或「高」精度。"),
             "en": tr("只听英文。"),
             "auto": tr("华语和马来文二选一，不含英文；夹杂时建议用 Gemini 云端。"),
             "zhen": tr("华语和英文二选一，也可夹杂在同一句里；夹杂时建议用 Gemini 云端。"),
             "mix": tr("华语、马来文、英文三种，可以夹杂在同一句里。夹杂最吃力，建议用 Gemini 云端。")}
    bar = ctk.CTkButton(win, text=tr("保存"), height=38, command=lambda: save())
    bar.pack(side="bottom", pady=10, padx=16, fill="x")
    f = ctk.CTkScrollableFrame(win, fg_color="transparent")
    f.pack(fill="both", expand=True, padx=4)

    ctk.CTkLabel(f, text="界面语言 / Interface language", font=("Sans", 14, "bold")).pack(pady=(8, 4))
    seg_u = ctk.CTkSegmentedButton(f, values=["中文", "English"])
    seg_u.set("English" if UI == "en" else "中文")
    seg_u.pack(padx=12, fill="x")

    ctk.CTkLabel(f, text=tr("窗口大小"), font=("Sans", 14, "bold")).pack(pady=(14, 4))
    inv_s = {tr(k): k for k in SIZES}
    seg_s = ctk.CTkSegmentedButton(f, values=list(inv_s.keys()))
    seg_s.set(tr(SIZE_NAME))
    seg_s.pack(padx=12, fill="x")

    ctk.CTkLabel(f, text=tr("说话语言"), font=("Sans", 14, "bold")).pack(pady=(14, 4))
    inv_g = {tr(v): k for k, v in LANG_NAMES.items()}
    opt_g = ctk.CTkOptionMenu(f, values=list(inv_g.keys()),
                              command=lambda v: gd.configure(text=gdesc[inv_g[v]]))
    opt_g.set(tr(LANG_NAMES[LANG]))
    opt_g.pack(padx=12, fill="x")
    gd = ctk.CTkLabel(f, text=gdesc[LANG], font=("Sans", 12), wraplength=300)
    gd.pack(pady=4)
    sw_dig = ctk.CTkSwitch(f, text=tr("马来文/自动：华语数字写成阿拉伯数字"), font=("Sans", 12))
    if DIGITS:
        sw_dig.select()
    sw_dig.pack(pady=(0, 2))
    ctk.CTkLabel(f, text=tr("（例如「十二号」→ 12号，「五零四五零」→ 50450）"), font=("Sans", 11),
                 text_color="#9aa0a6", wraplength=300).pack()
    sw_pl = ctk.CTkSwitch(f, text=tr("地名和常用词自动纠正"), font=("Sans", 12))
    if PLACES_FIX:
        sw_pl.select()
    sw_pl.pack(pady=(8, 2))
    ctk.CTkLabel(f, text=tr("（例如 jhoho balu → Johor Bahru，getai → kedai）"), font=("Sans", 11),
                 text_color="#9aa0a6", wraplength=300).pack()

    ctk.CTkLabel(f, text=tr("识别方式"), font=("Sans", 14, "bold")).pack(pady=(14, 4))
    inv_m = {tr(v): k for k, v in MODE_NAMES.items()}
    seg_m = ctk.CTkSegmentedButton(f, values=list(inv_m.keys()),
                                   command=lambda v: md.configure(text=mdesc[inv_m[v]]))
    seg_m.set(tr(MODE_NAMES[MODE]))
    seg_m.pack(padx=12, fill="x")
    md = ctk.CTkLabel(f, text=mdesc[MODE], font=("Sans", 12), wraplength=300)
    md.pack(pady=4)

    ctk.CTkLabel(f, text=tr("先试哪个云端服务（失败会自动试另一个）"), font=("Sans", 12),
                 wraplength=300).pack(pady=(10, 2))
    inv_p = {v: k for k, v in PROVIDERS.items()}
    seg_p = ctk.CTkSegmentedButton(f, values=list(PROVIDERS.values()))
    seg_p.set(PROVIDERS[PROVIDER])
    seg_p.pack(padx=12, fill="x")
    ents = {}
    for p in PROVIDERS:
        ctk.CTkLabel(f, text=tr("{name} 密钥").format(name=PROVIDERS[p]),
                     font=("Sans", 12)).pack(pady=(8, 0))
        ctk.CTkLabel(f, text=tr(SITES[p]), font=("Sans", 11), text_color="#9aa0a6",
                     wraplength=300).pack()
        e = ctk.CTkEntry(f, font=("Sans", 13), show="•")
        e.insert(0, KEYS.get(p, ""))
        e.pack(padx=12, fill="x", pady=2)
        add_context_menu(e._entry)
        ents[p] = e
    sw_show = ctk.CTkSwitch(f, text=tr("显示密钥（核对粘贴对不对）"), font=("Sans", 11),
                            command=lambda: [x.configure(show="" if sw_show.get() else "•")
                                             for x in ents.values()])
    sw_show.pack(pady=(4, 0))

    ctk.CTkLabel(f, text=tr("本地识别精度（越高越准，越慢）"), font=("Sans", 14, "bold"),
                 wraplength=300).pack(pady=(14, 4))
    inv_l = {tr(k): k for k in LEVELS}
    seg_l = ctk.CTkSegmentedButton(f, values=list(inv_l.keys()),
                                   command=lambda v: ld.configure(text=ldesc[inv_l[v]]))
    seg_l.set(tr(cur_level))
    seg_l.pack(padx=12, fill="x")
    ld = ctk.CTkLabel(f, text=ldesc[cur_level], font=("Sans", 12), wraplength=300)
    ld.pack(pady=4)

    sw_prev = ctk.CTkSwitch(f, text=tr("本地模式显示灰色实时预览"), font=("Sans", 12))
    if LIVE_PREVIEW:
        sw_prev.select()
    sw_prev.pack(pady=(10, 2))

    ctk.CTkLabel(f, text=tr("常用词（路名、店名等，逗号隔开；识别错了会按发音自动纠正）"), font=("Sans", 12),
                 wraplength=300).pack(pady=(10, 2))
    ent_h = ctk.CTkEntry(f, font=("Sans", 13))
    ent_h.insert(0, HINT_WORDS)
    ent_h.pack(padx=12, fill="x")
    add_context_menu(ent_h._entry)

    ctk.CTkLabel(f, text=tr("自定义替换（每行一条：识别错的 = 正确的）"), font=("Sans", 12),
                 wraplength=300).pack(pady=(12, 2))
    ctk.CTkLabel(f, text=tr("例如："), font=("Sans", 11), text_color="#9aa0a6").pack()
    ctk.CTkLabel(f, text="dungun murni = Tunku Munawir\nlehman = Lemon", font=("Sans", 11),
                 text_color="#9aa0a6").pack()
    ent_r = ctk.CTkTextbox(f, height=110, font=("Sans", 12), wrap="none")
    ent_r.insert("1.0", RULES)
    ent_r.pack(padx=12, fill="x", pady=(2, 8))
    add_context_menu(ent_r._textbox)

    def save():
        keys = {p: x.get().strip() for p, x in ents.items()}
        apply_settings(inv_m[seg_m.get()], inv_p[seg_p.get()], keys, inv_l[seg_l.get()],
                       sw_prev.get() == 1, ent_h.get().strip(), inv_g[opt_g.get()],
                       sw_dig.get() == 1, "en" if seg_u.get() == "English" else "zh",
                       sw_pl.get() == 1, ent_r.get("1.0", "end").strip(), inv_s[seg_s.get()])
        win.destroy()


btn.configure(command=toggle)
threading.Thread(target=load_models, daemon=True).start()
poll_window()
root.mainloop()
PYEOF
cat > "$APP/yuyin.svg" << 'SVGEOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256" xmlns:c2pa="http://c2pa.org/manifest"><metadata><c2pa:manifest>AAAWgmp1bWIAAAAeanVtZGMycGEAEQAQgAAAqgA4m3EDYzJwYQAAABZcanVtYgAAAEdqdW1kYzJtYQARABCAAACqADibcQN1cm46YzJwYTo1NDk2ZGExMS1lY2EzLTRlYjEtYjEyNS04YWIxZDJlNGZkM2QAAAADl2p1bWIAAAApanVtZGMyYXMAEQAQgAAAqgA4m3EDYzJwYS5hc3NlcnRpb25zAAAAALxqdW1iAAAARGp1bWRjYm9yABEAEIAAAKoAOJtxE2MycGEuaW5ncmVkaWVudC52MwAAAAAYYzJzaLhOrDgUKGvVmaPAnJpvOTYAAABwY2JvcqNpZGM6Zm9ybWF0bWltYWdlL3N2Zyt4bWxqaW5zdGFuY2VJRHgseG1wOmlpZDpkZGZkNDQyOC1iMDY3LTQwZjctYWVhMS1iODk3OGFmZGE4MmVscmVsYXRpb25zaGlwaHBhcmVudE9mAAAB4mp1bWIAAABBanVtZGNib3IAEQAQgAAAqgA4m3ETYzJwYS5hY3Rpb25zLnYyAAAAABhjMnNo9+2GbYj1zFgoET3jguu3ygAAAZljYm9yomdhY3Rpb25zgqJmYWN0aW9ua2MycGEub3BlbmVkanBhcmFtZXRlcnOha2luZ3JlZGllbnRzgaJjdXJseC1zZWxmI2p1bWJmPWMycGEuYXNzZXJ0aW9ucy9jMnBhLmluZ3JlZGllbnQudjNkaGFzaFggBtEIdIaSglnvqgLetroFXfHO7Dyh3sH5M2rmRGCZfzSkZmFjdGlvbngdY29tLmFudGhyb3BpYy5jbGF1ZGUucHJvdmlkZWRqcGFyYW1ldGVyc6F4H2NvbS5hbnRocm9waWMub3JpZ2luLWNvbmZpZGVuY2VndW5rbm93bmtkZXNjcmlwdGlvbnhmQ2xhdWRlIHByb3ZpZGVkIHRoaXMgZmlsZSBhdCB0aGUgcmVxdWVzdCBvZiBhIHVzZXIgYW5kIG1heSBoYXZlIGNyZWF0ZWQgb3IgbW9kaWZpZWQgdGhlIGZpbGUgY29udGVudHMubXNvZnR3YXJlQWdlbnShZG5hbWVmQ2xhdWRlcmFsbEFjdGlvbnNJbmNsdWRlZPUAAADIanVtYgAAAEBqdW1kY2JvcgARABCAAACqADibcRNjMnBhLmhhc2guZGF0YQAAAAAYYzJzaPUheiDJfZ/ltW0QN82yVaMAAACAY2JvcqVjYWxnZnNoYTI1NmNwYWRNAAAAAAAAAAAAAAAAAGRoYXNoWCCEcGMonPkwMx219AySN/vOy6QHjhn7YLfCRDdCbzojLGRuYW1lbmp1bWJmIG1hbmlmZXN0amV4Y2x1c2lvbnOBomVzdGFydBh9Zmxlbmd0aBkeBAAAAj5qdW1iAAAAJ2p1bWRjMmNsABEAEIAAAKoAOJtxA2MycGEuY2xhaW0udjIAAAACD2Nib3KlY2FsZ2ZzaGEyNTZpc2lnbmF0dXJleE1zZWxmI2p1bWJmPS9jMnBhL3VybjpjMnBhOjU0OTZkYTExLWVjYTMtNGViMS1iMTI1LThhYjFkMmU0ZmQzZC9jMnBhLnNpZ25hdHVyZWppbnN0YW5jZUlEeCx4bXA6aWlkOmNlMDM1NTVhLTgxNzktNGVkMi05ZWNkLWFjNWFlNDE3ZWFhNnJjcmVhdGVkX2Fzc2VydGlvbnODomN1cmx4LXNlbGYjanVtYmY9YzJwYS5hc3NlcnRpb25zL2MycGEuaW5ncmVkaWVudC52M2RoYXNoWCAG0Qh0hpKCWe+qAt62ugVd8c7sPKHewfkzauZEYJl/NKJjdXJseCpzZWxmI2p1bWJmPWMycGEuYXNzZXJ0aW9ucy9jMnBhLmFjdGlvbnMudjJkaGFzaFggP9ZBiOiGN7PPhqacRo9E//tUxtvSyuX/JPM1H+yZZeGiY3VybHgpc2VsZiNqdW1iZj1jMnBhLmFzc2VydGlvbnMvYzJwYS5oYXNoLmRhdGFkaGFzaFgggnfPgOaycduAPlFkIivT3ae/FKsd4Q8VzizaNQr047l0Y2xhaW1fZ2VuZXJhdG9yX2luZm+jZG5hbWVvQW50aHJvcGljIEZpbGVzZ3ZlcnNpb25lMS4wLjBrc3BlY1ZlcnNpb25lMi40LjAAABA4anVtYgAAAChqdW1kYzJjcwARABCAAACqADibcQNjMnBhLnNpZ25hdHVyZQAAABAIY2JvctKEWQISogEmGCFZAgowggIGMIIBjaADAgECAhRA5aAK7sI50L64g/oGQgU9Z1UTADAKBggqhkjOPQQDAzBJMRcwFQYDVQQKEw5BbnRocm9waWMsIFBCQzEuMCwGA1UEAxMlQW50aHJvcGljIENvbnRlbnQgQ3JlZGVudGlhbHMgUm9vdCBDQTAeFw0yNjA4MDcxODQzNTZaFw0yODA4MDYxOTQzNTZaMEQxFzAVBgNVBAoTDkFudGhyb3BpYywgUEJDMSkwJwYDVQQDEyBBbnRocm9waWMgQ2xhdWRlIENvbnRlbnQgU2lnbmluZzBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABJh6CmvLUBgFFNU0vUKlOVtE6djd17L5SuwX0LemFisBM3dkd/3cyjxFA3Qo5S46fX0/ihY0VZ7mfb9KF703t5OjWDBWMA4GA1UdDwEB/wQEAwIHgDAVBgNVHSUEDjAMBgorBgEEAYPoXgIBMAwGA1UdEwEB/wQCMAAwHwYDVR0jBBgwFoAUzlHiBIFOZFsj+OPEz5o+nMHXXMIwCgYIKoZIzj0EAwMDZwAwZAIwMXMdFJ4BetLLVY7ORuE9noqbbAZOZn/aArXyTwFAZfKrPzxF2vPoJNf1+UCdg1XGAjBwX1zd9WGqYkqmL5SFqw1QySjr1zJfpJM9+1rdDwSPLMOPOjKuiXjoU/pUUeG9RwmhY3BhZFkNngAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAPZYQD+N1rzGbo7ESmcTjPyA6VQBotfikBt7UZsQqmRGSFHg42fGlD/D4EX+2qROIuHG9Tmn/d+wFuXX0ymO4tGz/uM=</c2pa:manifest></metadata>
  <rect width="256" height="256" rx="56" fill="#2FA572"/>
  <rect x="96" y="40" width="64" height="116" rx="32" fill="#ffffff"/>
  <path d="M68 132c0 33 27 60 60 60s60-27 60-60" fill="none" stroke="#ffffff" stroke-width="14" stroke-linecap="round"/>
  <path d="M128 192v34M96 226h64" fill="none" stroke="#ffffff" stroke-width="14" stroke-linecap="round"/>
</svg>
SVGEOF

echo "== 4/5 安装识别组件（第一次要几分钟）=="
[ -d "$APP/venv" ] || python3 -m venv "$APP/venv"
"$APP/venv/bin/pip" install faster-whisper sounddevice numpy pillow customtkinter opencc-python-reimplemented

echo "== 5/5 创建图标 =="
mkdir -p "$HOME/.local/share/applications"
ENTRY="$HOME/.local/share/applications/yuyin.desktop"
cat > "$ENTRY" << EOT
[Desktop Entry]
Type=Application
Name=语音
Comment=点一下说话，自动变成文字
Exec=$APP/venv/bin/python $APP/yuyin.py
Icon=$APP/yuyin.svg
Terminal=false
Categories=Utility;Accessibility;
EOT
chmod +x "$ENTRY"
if [ -d "$DESK" ]; then
  cp "$ENTRY" "$DESK/yuyin.desktop"
  chmod +x "$DESK/yuyin.desktop"
  gio set "$DESK/yuyin.desktop" metadata::trusted true 2>/dev/null || true
fi

echo ""
echo "✅ 安装完成！桌面上和开始菜单里都有「语音」图标，双击就能用。"
echo "程序和虚拟环境都在：$APP"
echo "想卸载：bash yuyin-install.sh uninstall，或直接删除「语音」文件夹和桌面图标。"
