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
import threading, subprocess, time, json, os, io, wave, base64, re
import tkinter as tk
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
GROQ_URL = "https://api.groq.com/openai/v1/audio/transcriptions"
GROQ_LIST_URL = "https://api.groq.com/openai/v1/models"
# 模型名会自动查找并记住；Gemini 留空表示「第一次使用时自动选最新的 flash 模型」
MODELS = {"gemini": "", "groq": "whisper-large-v3"}
PROVIDERS = {"gemini": "Gemini", "groq": "Groq"}
SITES = {"gemini": "到 aistudio.google.com 用谷歌账号免费创建密钥",
         "groq": "到 console.groq.com 免费注册后创建密钥"}

LEVELS = {"快": ("base", 1), "标准": ("small", 5), "高": ("medium", 5)}
MODE_NAMES = {"local": "本地", "auto": "自动", "cloud": "云端"}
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
LANG_NAMES = {"zh": "华语", "ms": "马来文", "auto": "自动"}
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


def conv(s):
    s = _t2s(s)
    if LANG != "zh" and DIGITS:
        s = ms_numbers_to_digits(cn_numbers_to_digits(s))
    return s

# ---------- 设置（在软件里点「⚙ 设置」修改，会自动记住）----------
cur_level, MODE, LIVE_PREVIEW, HINT_WORDS = "标准", "local", True, ""
PROVIDER, KEYS = "gemini", {}
LANG, DIGITS = "zh", True   # 说话语言：zh 华语 / ms 马来文 / auto 自动；DIGITS 华语数字转阿拉伯数字
try:
    with open(CONF, encoding="utf-8") as f:
        _c = json.load(f)
    if _c.get("level") in LEVELS:
        cur_level = _c["level"]
    if _c.get("mode") in MODE_NAMES:
        MODE = _c["mode"]
    LIVE_PREVIEW = bool(_c.get("preview", LIVE_PREVIEW))
    HINT_WORDS = str(_c.get("hint", ""))
    if _c.get("lang") in LANG_NAMES:
        LANG = _c["lang"]
    DIGITS = bool(_c.get("digits", DIGITS))
    if _c.get("provider") in PROVIDERS:
        PROVIDER = _c["provider"]
    if isinstance(_c.get("models"), dict):
        for _k in MODELS:
            if _c["models"].get(_k):
                MODELS[_k] = str(_c["models"][_k])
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


def normalize(x):
    peak = float(np.abs(x).max()) if len(x) else 0.0
    return x * min(0.9 / peak, 8.0) if peak > 0 else x


def prompt_text(lang="zh", prefix=""):
    if lang == "ms":
        return ("Alamat di Malaysia: No. 12, Jalan Bunga Raya, Taman Desa, 58100 Kuala Lumpur, "
                "Wilayah Persekutuan. " + MALAY_WORDS + " Nombor: kosong, satu, dua, tiga, empat, lima, "
                "enam, tujuh, lapan, sembilan, sepuluh, sebelas, enam belas, dua puluh, "
                "empat puluh lapan, seratus, seribu. " + (HINT_WORDS or "") + " " + prefix[-60:])
    scr = "简体中文" if OUTPUT_CHINESE == "simplified" else "繁體中文"
    return f"以下是普通话的句子，使用{scr}和标点符号。" + (HINT_WORDS or "") + prefix[-40:]


def pick_lang(model, audio):
    """自动模式：在华语和马来文之间二选一（马来语常被识别成印尼语，一并算马来文）"""
    if LANG != "auto":
        return LANG
    try:
        probs = dict(model.detect_language(normalize(audio))[2])
        ms = probs.get("ms", 0.0) + probs.get("id", 0.0)
        zh = probs.get("zh", 0.0) + probs.get("yue", 0.0)
        return "ms" if ms > zh else "zh"
    except Exception:
        return "zh"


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
                       "lang": LANG, "digits": DIGITS},
                      f, ensure_ascii=False)
        os.chmod(CONF, 0o600)
    except Exception:
        pass


def _get_json(url, headers):
    headers = dict(headers, **{"User-Agent": "yuyin/1.0"})
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=20) as r:
        return json.loads(r.read().decode("utf-8"))


def discover_gemini():
    """向谷歌询问当前可用的模型，选最新的稳定版 flash 模型"""
    data = _get_json(f"{GEMINI_URL}?pageSize=200", {"x-goog-api-key": api_key("gemini")})
    best, bestv = None, -1.0
    for m in data.get("models", []):
        name = str(m.get("name", "")).replace("models/", "")
        if "generateContent" not in m.get("supportedGenerationMethods", []):
            continue
        mm = re.match(r"gemini-(\d+(?:\.\d+)?)-flash(.*)$", name)
        if not mm:
            continue
        if any(x in mm.group(2) for x in ("lite", "image", "tts", "live", "preview",
                                          "exp", "thinking", "audio")):
            continue
        v = float(mm.group(1))
        if v > bestv:
            best, bestv = name, v
    if best:
        return best
    for m in data.get("models", []):
        if str(m.get("name", "")).endswith("gemini-flash-latest"):
            return "gemini-flash-latest"
    raise RuntimeError("找不到可用的 Gemini 模型")


def discover_groq():
    data = _get_json(GROQ_LIST_URL, {"Authorization": "Bearer " + api_key("groq")})
    ids = [str(m.get("id", "")) for m in data.get("data", [])]
    ids = [i for i in ids if "whisper" in i and "distil" not in i]
    for want in ("whisper-large-v3", "whisper-large-v3-turbo"):
        if want in ids:
            return want
    if ids:
        return sorted(ids)[-1]
    raise RuntimeError("找不到可用的 Groq 语音模型")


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
                  "prompt": prompt_text("ms" if LANG == "ms" else "zh")}
        if LANG != "auto":
            fields["language"] = LANG
        body, ctype = build_multipart(fields, wav)
        req = urllib.request.Request(GROQ_URL, data=body, headers={
            "Authorization": "Bearer " + api_key("groq"), "Content-Type": ctype,
            "User-Agent": "yuyin/1.0"})
        with urllib.request.urlopen(req, timeout=30) as r:
            data = json.loads(r.read().decode("utf-8"))
        return conv(str(data.get("text", "")).strip())
    return _with_model_retry("groq", call)


def recognize_gemini(audio):
    scr = "简体中文" if OUTPUT_CHINESE == "simplified" else "繁體中文"
    if LANG == "ms":
        ask = ("请逐字转写这段音频里的马来西亚马来文（Bahasa Melayu）语音，用马来文拼写输出，"
               "不要翻译成中文或英文。地址里的数字请写成阿拉伯数字，例如 No. 12、50450。"
               f"常见地址用词：{MALAY_WORDS}")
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
    body = json.dumps({
        "contents": [{"parts": [{"text": ask},
                                {"inline_data": {"mime_type": "audio/wav", "data": wav64}}]}],
        "generationConfig": {"temperature": 0}}).encode("utf-8")

    def call(model):
        req = urllib.request.Request(f"{GEMINI_URL}/{model}:generateContent", data=body,
                                     headers={"x-goog-api-key": api_key("gemini"),
                                              "Content-Type": "application/json",
                                              "User-Agent": "yuyin/1.0"})
        with urllib.request.urlopen(req, timeout=40) as r:
            data = json.loads(r.read().decode("utf-8"))
        try:
            parts = data["candidates"][0]["content"]["parts"]
            text = "".join(p.get("text", "") for p in parts).strip()
        except Exception:
            text = ""
        return conv(text)
    return _with_model_retry("gemini", call)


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
            cloud_note = PROVIDERS[p] + ("，" + "，".join(fails) if fails else "")
            return text
        except Exception as e:
            fails.append(f"{PROVIDERS[p]}失败：{why(e)[:28]}")
    raise RuntimeError("；".join(fails) or "没有可用的密钥")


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
        base = {401: "密钥不对或被拒绝", 403: "被拒绝（密钥不对或地区不支持）",
                429: "额度用完或请求太频繁", 400: "请求被拒绝",
                404: "找不到模型"}.get(e.code, f"服务器错误 {e.code}")
        try:
            msg = json.loads(e.read().decode("utf-8"))["error"]["message"]
            return f"{base}：{str(msg)[:40]}"
        except Exception:
            return base
    if isinstance(e, urllib.error.URLError):
        return "没有网络"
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

root = ctk.CTk()
root.title("语音")
root.geometry("360x232+40+40")
root.attributes("-topmost", True)
try:
    root.attributes("-alpha", ALPHA)
except Exception:
    pass

top = ctk.CTkFrame(root, fg_color="transparent")
top.pack(fill="x", padx=14, pady=(6, 0))
cfg_btn = ctk.CTkButton(top, text="⚙ 设置", width=72, height=26, font=("Sans", 12),
                        corner_radius=10, fg_color="#444444", hover_color="#666666",
                        command=lambda: open_settings())
cfg_btn.pack(side="right")
status = ctk.CTkLabel(top, text="正在加载模型…", font=("Sans", 12), wraplength=250,
                      justify="left", anchor="w")
status.pack(side="left", fill="x", expand=True)

row = ctk.CTkFrame(root, fg_color="transparent")
row.pack(fill="x", padx=14, pady=2)

btn = ctk.CTkButton(row, text="加载中…", font=("Sans", 17, "bold"), height=40,
                    corner_radius=16, state="disabled", fg_color=GRAY)
btn.pack(side="left", fill="x", expand=True)

sw = ctk.CTkSwitch(root, text="识别完自动粘贴到刚才的窗口", font=("Sans", 12))
sw.select()
sw.pack(side="bottom", pady=(2, 6))

clr = ctk.CTkButton(row, text="🗑 清除", font=("Sans", 13), width=72, height=40,
                    corner_radius=12, fg_color="#444444", hover_color="#666666",
                    command=lambda: clear_all())
clr.pack(side="left", padx=(6, 0))

box = ctk.CTkTextbox(root, font=("Sans", 16), corner_radius=10, wrap="word",
                     activate_scrollbars=True)
box.pack(fill="both", expand=True, padx=14, pady=6)
box._textbox.tag_config("draft", foreground="#9aa0a6")
add_context_menu(box._textbox)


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
    btn.configure(text="🎤 点击说话", state="normal", fg_color=GREEN)
    status.configure(text=f"准备好了（{MODE_NAMES[eff_mode()]}模式·{LANG_NAMES[LANG]}），点绿色按钮说话。")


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
                txt = recognize_local(seg, "".join(committed))
                if txt:
                    committed.append(txt)
            cut += sp
            last_prev = 0
            done = "".join(committed)
            root.after(0, lambda d=done: show_parts(d, ""))
            continue
        if use_preview() and len(tail) - last_prev >= SR:
            last_prev = len(tail)
            part = tail[-SR * 25:]
            if has_speech(part):
                segs, _ = live_model.transcribe(part, language=(None if LANG == "auto" else LANG), beam_size=1, best_of=1,
                                                temperature=0.0, condition_on_previous_text=False,
                                                vad_filter=True)
                txt = conv("".join(s.text for s in segs).strip())
                if recording and txt:
                    done = "".join(committed)
                    root.after(0, lambda d=done, t=txt: show_parts(d, t))
            continue
        time.sleep(0.2)


def toggle():
    global recording, stream, frames, worker, cut, committed
    if not recording:
        if MODE == "cloud" and not have_any_key():
            status.configure(text="云端模式要先点「⚙ 设置」填写密钥。")
            return
        frames, cut, committed = [], 0, []
        stream = sd.InputStream(samplerate=SR, channels=1, dtype="float32", callback=callback)
        stream.start()
        recording = True
        btn.configure(text="⏹ 说完了，点这里", fg_color=RED)
        box.delete("1.0", "end")
        if eff_mode() == "local":
            status.configure(text="🔴 正在听…灰字是预览，说完一句会自动修正。" if use_preview()
                             else "🔴 正在听…说完一句会自动识别，说完请再点一下。")
            worker = threading.Thread(target=worker_loop, daemon=True)
            worker.start()
        else:
            worker = None
            status.configure(text="🔴 正在听…说完请再点一下（云端识别）。")
    else:
        stream.stop(); stream.close()
        recording = False
        btn.configure(text="识别中…", state="disabled", fg_color=GRAY)
        status.configure(text="正在识别…")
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
                cloud_note = "云端都失败，已改用本地：" + why(e)[:60]
                ui_status("云端不可用，改用本地识别…")
                text = recognize_local(audio) if has_speech(audio) else ""
        else:
            tail = audio[cut:]
            last = recognize_local(tail, "".join(committed)) if has_speech(tail) else ""
            text = "".join(committed) + last
    except Exception as e:
        ui_status("识别失败：" + why(e))
        root.after(0, lambda: finish("", err=True))
        return
    root.after(0, lambda: finish(text.strip()))


def clear_all():
    """清空小窗口；并把刚才自动粘贴出去的字，在原窗口里用退格键删掉"""
    global pasted_win, pasted_len
    if recording:
        return
    box.delete("1.0", "end")
    msg = "🗑 已清空，可以重新说话。"
    if pasted_win and pasted_len > 0:
        try:
            subprocess.run(["xdotool", "windowactivate", "--sync", pasted_win])
            time.sleep(0.2)
            subprocess.run(["xdotool", "key", "--clearmodifiers"] + ["BackSpace"] * min(pasted_len, 2000))
            msg = "🗑 已删除刚才粘贴的文字，可以重新说话。"
        except Exception:
            pass
    pasted_win, pasted_len = None, 0
    status.configure(text=msg)


def finish(text, err=False):
    global pasted_win, pasted_len
    btn.configure(text="🎤 点击说话", state="normal", fg_color=GREEN)
    if not text:
        if not err:
            status.configure(text="没听清，请再点一次说话。")
        return
    show_parts(text, "")
    subprocess.run(["xclip", "-selection", "clipboard"], input=text.encode())
    msg = "✅ 已复制，按 Ctrl+V 可粘贴。"
    if sw.get() == 1 and last_win:
        try:
            subprocess.run(["xdotool", "windowactivate", "--sync", last_win])
            time.sleep(0.2)
            subprocess.run(["xdotool", "key", "--clearmodifiers", "ctrl+v"])
            msg = "✅ 已粘贴到刚才的窗口，也已复制。"
            pasted_win, pasted_len = last_win, len(text)
        except Exception:
            pass
    if cloud_note:
        msg += f"（{cloud_note}）"
    status.configure(text=msg)


def apply_settings(mode, provider, keys, level, preview, hint, lang, digits):
    global MODE, PROVIDER, KEYS, cur_level, FINAL_MODEL, BEAM_SIZE, LIVE_PREVIEW, HINT_WORDS
    global LANG, DIGITS
    MODE, PROVIDER, KEYS, cur_level = mode, provider, keys, level
    LANG, DIGITS = lang, digits
    FINAL_MODEL, BEAM_SIZE = LEVELS[level]
    LIVE_PREVIEW, HINT_WORDS = preview, hint
    save_conf()
    need = MODE != "cloud" and (FINAL_MODEL != loaded_final or (LIVE_PREVIEW and live_model is None))
    if need:
        btn.configure(text="切换中…", state="disabled", fg_color=GRAY)
        status.configure(text="正在加载本地模型…第一次用要下载，请稍等。")
        threading.Thread(target=load_models, daemon=True).start()
    else:
        msg = f"已保存（{MODE_NAMES[eff_mode()]}模式）。"
        if MODE != "local" and not have_any_key():
            msg += "还没填密钥，暂按本地运行。"
        status.configure(text=msg)


def open_settings():
    if recording:
        return
    win = ctk.CTkToplevel(root)
    win.title("设置")
    win.geometry("360x740+60+5")
    win.attributes("-topmost", True)
    win.after(150, win.lift)
    mdesc = {"本地": "完全离线，免费不限量，声音不上传，速度取决于你的电脑。",
             "自动": "先用首选云端，失败换另一个云端，都失败才用本地。至少填一个密钥。",
             "云端": "只用云端（首选失败会换另一个），必须联网，声音会上传给服务商。"}
    ldesc = {"快": "base 模型：最快，准确度一般。",
             "标准": "small 模型：更准，慢约 3 倍（第一次要下载约 460MB）。",
             "高": "medium 模型：最准也最慢（第一次要下载约 1.5GB）。"}
    bar = ctk.CTkButton(win, text="保存", height=38, command=lambda: save())
    bar.pack(side="bottom", pady=10, padx=16, fill="x")
    f = ctk.CTkScrollableFrame(win, fg_color="transparent")
    f.pack(fill="both", expand=True, padx=4)

    ctk.CTkLabel(f, text="说话语言", font=("Sans", 14, "bold")).pack(pady=(8, 4))
    gdesc = {"华语": "只听华语（普通话）。",
             "马来文": "只听马来文，已内置地址词库。本地小模型的马来文数字容易写错，建议用云端或「高」精度。",
             "自动": "华语和马来文二选一，也可夹杂（夹杂时建议用 Gemini 云端）。"}
    seg_g = ctk.CTkSegmentedButton(f, values=list(LANG_NAMES.values()),
                                   command=lambda v: gd.configure(text=gdesc[v]))
    seg_g.set(LANG_NAMES[LANG])
    seg_g.pack(padx=12, fill="x")
    gd = ctk.CTkLabel(f, text=gdesc[LANG_NAMES[LANG]], font=("Sans", 12), wraplength=300)
    gd.pack(pady=4)
    sw_dig = ctk.CTkSwitch(f, text="马来文/自动：华语数字写成阿拉伯数字", font=("Sans", 12))
    if DIGITS:
        sw_dig.select()
    sw_dig.pack(pady=(0, 2))
    ctk.CTkLabel(f, text="（例如「十二号」→ 12号，「五零四五零」→ 50450）", font=("Sans", 11),
                 text_color="#9aa0a6").pack()

    ctk.CTkLabel(f, text="识别方式", font=("Sans", 14, "bold")).pack(pady=(14, 4))
    seg_m = ctk.CTkSegmentedButton(f, values=list(MODE_NAMES.values()),
                                   command=lambda v: md.configure(text=mdesc[v]))
    seg_m.set(MODE_NAMES[MODE])
    seg_m.pack(padx=12, fill="x")
    md = ctk.CTkLabel(f, text=mdesc[MODE_NAMES[MODE]], font=("Sans", 12), wraplength=300)
    md.pack(pady=4)

    ctk.CTkLabel(f, text="先试哪个云端服务（失败会自动试另一个）", font=("Sans", 12)).pack(pady=(10, 2))
    inv_p = {v: k for k, v in PROVIDERS.items()}
    seg_p = ctk.CTkSegmentedButton(f, values=list(PROVIDERS.values()))
    seg_p.set(PROVIDERS[PROVIDER])
    seg_p.pack(padx=12, fill="x")
    ents = {}
    for p in PROVIDERS:
        ctk.CTkLabel(f, text=f"{PROVIDERS[p]} 密钥", font=("Sans", 12)).pack(pady=(8, 0))
        ctk.CTkLabel(f, text=SITES[p], font=("Sans", 11), text_color="#9aa0a6",
                     wraplength=300).pack()
        e = ctk.CTkEntry(f, font=("Sans", 13), show="•")
        e.insert(0, KEYS.get(p, ""))
        e.pack(padx=12, fill="x", pady=2)
        add_context_menu(e._entry)
        ents[p] = e
    sw_show = ctk.CTkSwitch(f, text="显示密钥（核对粘贴对不对）", font=("Sans", 11),
                            command=lambda: [x.configure(show="" if sw_show.get() else "•")
                                             for x in ents.values()])
    sw_show.pack(pady=(4, 0))

    ctk.CTkLabel(f, text="本地识别精度（越高越准，越慢）", font=("Sans", 14, "bold")).pack(pady=(14, 4))
    seg_l = ctk.CTkSegmentedButton(f, values=list(LEVELS.keys()),
                                   command=lambda v: ld.configure(text=ldesc[v]))
    seg_l.set(cur_level)
    seg_l.pack(padx=12, fill="x")
    ld = ctk.CTkLabel(f, text=ldesc[cur_level], font=("Sans", 12), wraplength=300)
    ld.pack(pady=4)

    sw_prev = ctk.CTkSwitch(f, text="本地模式显示灰色实时预览", font=("Sans", 12))
    if LIVE_PREVIEW:
        sw_prev.select()
    sw_prev.pack(pady=(10, 2))

    ctk.CTkLabel(f, text="常用词（逗号隔开，帮助识别同音字）", font=("Sans", 12)).pack(pady=(10, 2))
    ent_h = ctk.CTkEntry(f, font=("Sans", 13))
    ent_h.insert(0, HINT_WORDS)
    ent_h.pack(padx=12, fill="x")
    add_context_menu(ent_h._entry)

    def save():
        inv = {v: k for k, v in MODE_NAMES.items()}
        keys = {p: x.get().strip() for p, x in ents.items()}
        inv_g = {v: k for k, v in LANG_NAMES.items()}
        apply_settings(inv[seg_m.get()], inv_p[seg_p.get()], keys, seg_l.get(),
                       sw_prev.get() == 1, ent_h.get().strip(),
                       inv_g[seg_g.get()], sw_dig.get() == 1)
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
"$APP/venv/bin/pip" install faster-whisper sounddevice numpy customtkinter opencc-python-reimplemented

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
