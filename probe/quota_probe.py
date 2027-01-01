#!/usr/bin/env python3
from __future__ import annotations
"""
quota_probe.py — 统一采集 Codex / Claude / Z.AI / Kimi / DeepSeek / OpenCode Go / Cursor / Grok / Antigravity 用量与余额。
输出一份 JSON 数组到 stdout，供 QuotaIsle 渲染。

每个采集器都用 try/except 包住：单家失败不影响其它几家，
失败时返回 status="error" + 简短原因，UI 据此降级显示。
"""
import json, os, re, base64, subprocess, time
from datetime import datetime, timezone
from pathlib import Path

HOME = os.path.expanduser("~")


def _now() -> float:
    return time.time()


def _human_reset(epoch: float) -> str:
    """把重置时间戳转成 '3h12m' 这样的倒计时。"""
    if not epoch:
        return ""
    delta = int(epoch - _now())
    if delta <= 0:
        return "now"
    h, rem = divmod(delta, 3600)
    m = rem // 60
    if h >= 24:
        d = h // 24
        return f"{d}d{h % 24}h"
    if h:
        return f"{h}h{m}m"
    return f"{m}m"


# ───────────────────────── Codex ─────────────────────────
_CODEX_CACHE = os.path.join(HOME, ".cache", "notchquota_codex.json")
_CODEX_TTL = 300          # 层1: 轻缓存 5 分钟(用量变化不快,减少撞墙频率)
_CODEX_FAIL_FILE = os.path.join(HOME, ".cache", "notchquota_codex_fails")
_CODEX_FAIL_THRESHOLD = 2 # 连续失败 2 次后进入退避
_CODEX_BACKOFF_TTL = 300  # 退避期间最多 5 分钟试一次(不每分钟撞墙)
_CODEX_LOG = os.path.join(HOME, ".cache", "notchquota_codex.log")


def _codex_fail_count() -> int:
    try:
        return int(open(_CODEX_FAIL_FILE).read().strip() or "0")
    except Exception:
        return 0


def _codex_record_fail():
    try:
        os.makedirs(os.path.dirname(_CODEX_FAIL_FILE), exist_ok=True)
        n = _codex_fail_count() + 1
        open(_CODEX_FAIL_FILE, "w").write(str(n))
    except Exception:
        pass


def _codex_reset_fails():
    try:
        os.remove(_CODEX_FAIL_FILE)
    except FileNotFoundError:
        pass
    except Exception:
        pass


def _codex_log(msg: str) -> None:
    try:
        os.makedirs(os.path.dirname(_CODEX_LOG), exist_ok=True)
        with open(_CODEX_LOG, "a") as f:
            f.write(f"{datetime.now().isoformat(timespec='seconds')} {msg}\n")
    except Exception:
        pass


def _codex_cached_result(detail: str) -> dict | None:
    try:
        if os.path.exists(_CODEX_CACHE):
            d = json.load(open(_CODEX_CACHE))
            if d.get("status") == "ok":
                d.setdefault("sampledAt", os.path.getmtime(_CODEX_CACHE))
                d["detail"] = detail
                return d
    except Exception:
        pass
    return None


def _codex_metrics_by_label(result: dict) -> dict[str, dict]:
    return {
        metric.get("label", ""): metric
        for metric in result.get("metrics", [])
        if isinstance(metric, dict)
    }


def _codex_all_windows_zero(result: dict) -> bool:
    """只把两个窗口同时为 0 视为可疑，单窗口归零可能是正常重置。"""
    metrics = _codex_metrics_by_label(result)
    windows = [metrics.get("5h 窗口"), metrics.get("周窗口")]
    return all(metric is not None and metric.get("used_pct") == 0 for metric in windows)


def _codex_has_usage(result: dict) -> bool:
    return any(
        isinstance(metric, dict) and (metric.get("used_pct") or 0) > 0
        for metric in result.get("metrics", [])
    )


def _codex_same_reset_cycle(current: dict, cached: dict) -> bool:
    """只有重置时间戳一致时才用旧值兜底，避免掩盖真实的新周期归零。"""
    current_metrics = _codex_metrics_by_label(current)
    cached_metrics = _codex_metrics_by_label(cached)
    for label in ("5h 窗口", "周窗口"):
        current_reset = current_metrics.get(label, {}).get("reset_at")
        cached_reset = cached_metrics.get(label, {}).get("reset_at")
        if not current_reset or current_reset != cached_reset:
            return False
    return True


def _codex_window_label(window: dict, fallback: str) -> str:
    """按窗口时长识别 5h/周额度；primary/secondary 的含义会随套餐变化。"""
    seconds = window.get("limit_window_seconds") or 0
    try:
        seconds = int(seconds)
    except (TypeError, ValueError):
        seconds = 0
    if 4 * 3600 <= seconds <= 6 * 3600:
        return "5h 窗口"
    if 6 * 24 * 3600 <= seconds <= 8 * 24 * 3600:
        return "周窗口"
    return fallback


def _codex_metrics_from_rate_limit(rate_limit: dict) -> list[dict]:
    """把 wham 的窗口转换为 UI 指标，并保持 5h 在前、周窗口在后。"""
    metrics_by_label = {}
    for key, fallback in (
        ("primary_window", "5h 窗口"),
        ("secondary_window", "周窗口"),
    ):
        window = rate_limit.get(key) or {}
        if not window:
            continue
        label = _codex_window_label(window, fallback)
        metrics_by_label[label] = {
            "label": label,
            "used_pct": round(window.get("used_percent", 0), 1),
            "reset": _human_reset(window.get("reset_at", 0)),
            "reset_at": window.get("reset_at", 0),
        }
    return [
        metrics_by_label[label]
        for label in ("5h 窗口", "周窗口")
        if label in metrics_by_label
    ]


def _probe_codex_fresh() -> dict:
    """实际调 wham/usage API 取 Codex 实时用量(无门控)。"""
    out = {
        "id": "codex", "name": "Codex", "plan": "ChatGPT Plan",
        "status": "error", "detail": "", "metrics": [],
        "url": "https://chatgpt.com/codex/cloud/settings/analytics",
    }
    try:
        auth_path = os.path.join(HOME, ".codex", "auth.json")
        if not os.path.exists(auth_path):
            out["detail"] = "未找到 auth.json(请先登录 Codex)"
            return out
        auth = json.load(open(auth_path))
        tokens = auth.get("tokens", {})
        access = tokens.get("access_token", "")
        acct = tokens.get("account_id", "")
        if not access or not acct:
            out["detail"] = "无有效凭证"
            return out

        import urllib.request, urllib.error
        req = urllib.request.Request(
            "https://chatgpt.com/backend-api/wham/usage",
            headers={
                "Authorization": f"Bearer {access}",
                "ChatGPT-Account-Id": acct,
                "User-Agent": "codex_cli_rs/0.1.0",
                "Accept": "application/json",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=15) as r:
                data = json.loads(r.read())
        except urllib.error.HTTPError as e:
            if e.code == 401:
                out["detail"] = "token 过期(请运行 codex 刷新)"
            else:
                out["detail"] = f"HTTP {e.code}"
            return out
        except urllib.error.URLError as e:
            reason = getattr(e, "reason", e)
            out["detail"] = "网络波动"
            out["transient"] = True
            _codex_log(f"URLError: {reason}")
            return out

        rl = data.get("rate_limit", {})
        plan = data.get("plan_type", "")
        out["plan"] = f"ChatGPT {plan.capitalize()}" if plan else "ChatGPT Plan"

        out["metrics"] = _codex_metrics_from_rate_limit(rl)
        out["status"] = "ok"
        out["detail"] = "实时"
    except Exception as e:
        out["detail"] = f"{type(e).__name__}"
    return out


def probe_codex() -> dict:
    """Codex 用量,带 soft-block 防护:
    - 层1 轻缓存: 5 分钟(用量变化不快,减少撞墙频率)
    - 层2 失败退避: 连续失败 2 次后,5 分钟才试一次(不每分钟撞墙);
      成功立刻清零恢复正常。
    强制刷新(展开面板)时跳过缓存,但退避仍生效(避免手动触发也撞墙)。"""
    forced = os.environ.get("NOTCHQUOTA_FORCE") == "1"
    fails = _codex_fail_count()

    # 层2: 退避中 — 优先返回上次成功缓存(保持 UI 不被打断),只有完全没有缓存时才显示橙色提示
    in_backoff = fails >= _CODEX_FAIL_THRESHOLD
    try:
        recently_failed = in_backoff and _now() - os.path.getmtime(_CODEX_FAIL_FILE) < _CODEX_BACKOFF_TTL
    except FileNotFoundError:
        recently_failed = False
    if recently_failed and not forced:
        cached = _codex_cached_result("节点不通,显示上次结果")
        if cached:
            return cached
        # 没有缓存(首次就失败)→ 只能显示橙色提示
        return {
            "id": "codex", "name": "Codex", "plan": "ChatGPT Plan",
            "status": "error", "detail": f"节点不通(已降频)",
            "metrics": [], "url": "https://chatgpt.com/codex/cloud/settings/analytics",
        }

    # 层1: 轻缓存(非强制刷新时)
    if not forced:
        try:
            if os.path.exists(_CODEX_CACHE):
                age = _now() - os.path.getmtime(_CODEX_CACHE)
                if age < _CODEX_TTL:
                    d = json.load(open(_CODEX_CACHE))
                    if d.get("status") == "ok":
                        d.setdefault("sampledAt", _now() - age)
                        d["detail"] = f"缓存{int(age/60)}m"
                        return d
        except Exception:
            pass

    # 真正发请求
    result = _probe_codex_fresh()
    if result.get("status") == "ok":
        if _codex_all_windows_zero(result):
            # wham/usage 偶尔会在同一统计周期内暂时返回全 0，先给后端一次短暂同步机会。
            _codex_log("all-zero usage response; retrying once")
            time.sleep(1)
            retried = _probe_codex_fresh()
            if retried.get("status") == "ok":
                result = retried
                if _codex_has_usage(result):
                    _codex_log("all-zero usage response recovered on retry")
            else:
                _codex_log(f"all-zero usage retry failed: {retried.get('detail', 'unknown')}")

            # 两次都是 0 且重置时间未变化，说明不是新周期：保留上一份可信结果，且不污染缓存。
            if _codex_all_windows_zero(result):
                cached = _codex_cached_result("统计同步中,显示上次结果")
                if cached and _codex_has_usage(cached) and _codex_same_reset_cycle(result, cached):
                    _codex_log("all-zero usage response kept cached result from same reset cycle")
                    _codex_reset_fails()
                    return cached

        result["sampledAt"] = _now()
        _codex_reset_fails()    # 成功 → 清零,恢复正常频率
        try:
            os.makedirs(os.path.dirname(_CODEX_CACHE), exist_ok=True)
            json.dump(result, open(_CODEX_CACHE, "w"), ensure_ascii=False)
        except Exception:
            pass
    elif result.get("transient"):
        _codex_record_fail()
        cached = _codex_cached_result("网络波动,显示上次结果")
        if cached:
            return cached
    else:
        _codex_record_fail()     # 失败 → 计数,触发退避
    return result


# ───────────────────────── Claude ─────────────────────────
def _claude_get_token() -> dict:
    """从 keychain 读 Claude Code 的 OAuth 凭证。仅取用量查询需要的字段。"""
    raw = subprocess.run(
        ["security", "find-generic-password", "-s", "Claude Code-credentials", "-w"],
        capture_output=True, text=True, timeout=8,
    ).stdout.strip()
    if not raw:
        return {}
    try:
        cred = json.loads(raw)
        oauth = cred.get("claudeAiOauth", {})
        return {
            "token": oauth.get("accessToken", ""),
            "sub": oauth.get("subscriptionType", ""),
        }
    except Exception:
        return {}


_CLAUDE_CACHE = os.path.join(HOME, ".cache", "notchquota_claude.json")
_CLAUDE_TTL = 900


def probe_claude() -> dict:
    """Read Claude Code's subscription usage without sending a model request."""
    import urllib.request, urllib.error
    out = dict(id="claude", name="Claude", plan="Claude", status="error", detail="",
               metrics=[], url="https://claude.ai/settings/usage")
    try:
        if os.environ.get("NOTCHQUOTA_FORCE") != "1" and os.path.exists(_CLAUDE_CACHE):
            stamp = os.path.getmtime(_CLAUDE_CACHE)
            if _now() - stamp < _CLAUDE_TTL:
                try:
                    with open(_CLAUDE_CACHE) as cache:
                        cached = json.load(cache)
                    if cached.get("status") == "ok":
                        cached.setdefault("sampledAt", stamp)
                        return cached
                except (OSError, ValueError):
                    pass
        cred = _claude_get_token()
        if not cred.get("token"):
            out["detail"] = "未登录 Claude Code"
            return out
        req = urllib.request.Request("https://api.anthropic.com/api/oauth/usage", headers={
            "Authorization": "Bearer " + cred["token"], "anthropic-beta": "oauth-2025-04-20",
        })
        with urllib.request.urlopen(req, timeout=15) as response:
            data = json.load(response)
        for key, label in [("five_hour", "5h 窗口"), ("seven_day", "周窗口")]:
            window = data.get(key) or {}
            if window.get("utilization") is None:
                continue
            raw = window.get("resets_at")
            reset = datetime.fromisoformat(raw.replace("Z", "+00:00")).timestamp() if raw else 0
            out["metrics"].append(dict(label=label, used_pct=float(window["utilization"]),
                                       reset_at=reset, reset=_human_reset(reset)))
        if not out["metrics"]:
            out["detail"] = "账户未返回额度窗口"
            return out
        out.update(status="ok", detail="实时", sampledAt=_now(), plan=cred.get("sub") or "Claude")
        try:
            os.makedirs(os.path.dirname(_CLAUDE_CACHE), exist_ok=True)
            with open(_CLAUDE_CACHE, "w") as cache:
                json.dump(out, cache)
        except OSError:
            pass
    except urllib.error.HTTPError as error:
        out["detail"] = "请在 Claude Code 重新登录" if error.code == 401 else f"HTTP {error.code}"
    except Exception as error:
        out["detail"] = type(error).__name__
    return out


# ─────────────────────── API key 来源 ───────────────────────
# 查找顺序: macOS Keychain(service = NotchQuota/<服务商>)
#   → ~/.config/quotaisle/keys.env(KEY=VALUE 每行一个)。
# 写入 Keychain 示例:
#   security add-generic-password -s NotchQuota/kimi -a "$USER" -w <key>

def _config_file(name: str) -> Path:
    root = Path(HOME, ".config")
    current = root / "quotaisle" / name
    legacy = root / "notchquota" / name
    if os.path.lexists(current) or not legacy.is_file():
        return current
    if legacy.is_symlink() or legacy.parent.is_symlink():
        return legacy

    try:
        current.parent.mkdir(mode=0o700, exist_ok=True)
        legacy.chmod(0o600)
        # 同一份凭据可能被多个采集器同时读取。link 原子发布，已有目标优先。
        os.link(legacy, current)
        legacy.unlink()
        legacy.parent.rmdir()  # 仅移除已空的旧目录
    except OSError:
        if not os.path.lexists(current):
            return legacy
    return current


def _find_key(keychain_service: str, env_names) -> str:
    """Keychain → QuotaIsle keys.env,找到第一个非空 key。"""
    try:
        r = subprocess.run(
            ["security", "find-generic-password", "-s", keychain_service, "-w"],
            capture_output=True, text=True, timeout=5)
        if r.returncode == 0:
            key = r.stdout.strip()
            if key:
                return key
    except Exception:
        pass

    pat = re.compile(r'\s*(' + '|'.join(env_names) + r')\s*=\s*["\']?([A-Za-z0-9._\-]+)')
    try:
        with _config_file("keys.env").open() as f:
            for line in f:
                m = pat.match(line)
                if m:
                    return m.group(2)
    except Exception:
        pass
    return ""


# ─────────────────────── Z.AI Coding Plan ───────────────────────
# 用 Z.AI/GLM 的 API key 查 coding plan 真实配额。
# bigmodel.cn(中国站)与 api.z.ai(全球站)账号体系不互通,两站接口都试,
# 记住上次成功的站,避免每次都先撞一次 401。

_ZAI_KEYCHAIN_SERVICE = "NotchQuota/zai"
_ZAI_ENDPOINTS = [
    ("https://open.bigmodel.cn/api/monitor/usage/quota/limit", "bigmodel.cn"),
    ("https://api.z.ai/api/monitor/usage/quota/limit", "z.ai"),
]
_ZAI_SITE_FILE = os.path.join(HOME, ".cache", "notchquota_zai_site")
_zai_last_good = ""          # 上次成功站点的 url,优先重试(app 每次轮请新起进程,需落盘)


def _zai_find_key() -> str:
    return _find_key(_ZAI_KEYCHAIN_SERVICE,
                     ["ZAI_API_KEY", "GLM_API_KEY", "Z_AI_API_KEY", "ZHIPUAI_API_KEY"])


def _zai_fetch_limits(key: str):
    """调配额接口,返回 (limits, None);全部失败返回 (None, 错误摘要)。

    注意: quota/limit 认证失败时 HTTP 状态码是 200,失败信息在 body 里
    ({"code":1000,"msg":"身份验证失败","success":false}),必须检查 success。"""
    global _zai_last_good
    import urllib.request, urllib.error
    if not _zai_last_good:
        try:
            cached = open(_ZAI_SITE_FILE).read().strip()
            _zai_last_good = cached if cached in [u for u, _ in _ZAI_ENDPOINTS] else ""
        except Exception:
            _zai_last_good = ""
    urls = ([_zai_last_good] if _zai_last_good else []) + \
           [u for u, _ in _ZAI_ENDPOINTS if u != _zai_last_good]
    last_err = ""
    for url in urls:
        site = dict(_ZAI_ENDPOINTS).get(url, url)
        req = urllib.request.Request(
            url, headers={"Authorization": f"Bearer {key}", "Accept": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=15) as r:
                data = json.loads(r.read())
        except urllib.error.HTTPError as e:
            last_err = f"{site}: HTTP {e.code}" + ("(key 无效)" if e.code == 401 else "")
            continue
        except Exception as e:
            last_err = f"{site}: {type(e).__name__}"
            continue

        if not data.get("success"):
            msg = str(data.get("msg") or f"code {data.get('code')}")
            last_err = f"{site}: {'key 无效' if data.get('code') == 1000 else msg}"
            continue

        limits = (data.get("data") or {}).get("limits") or []
        if not limits:
            last_err = f"{site}: 响应无窗口数据"
            continue
        _zai_last_good = url
        try:
            os.makedirs(os.path.dirname(_ZAI_SITE_FILE), exist_ok=True)
            open(_ZAI_SITE_FILE, "w").write(url)
        except Exception:
            pass
        return limits, None
    return None, last_err


def probe_hermes() -> dict:
    """调 Z.AI coding plan 用量 API,返回 5h/周窗口的真实配额。"""
    out = {
        "id": "hermes", "name": "Z.AI", "plan": "Coding Plan",
        "status": "error", "detail": "", "metrics": [],
        "url": "https://open.bigmodel.cn/coding-plan/personal/usage",
    }
    try:
        key = _zai_find_key()
        if not key:
            out["detail"] = "未配置 Z.AI key(请写入 keys.env)"
            return out

        limits, err = _zai_fetch_limits(key)
        if err:
            out["detail"] = err
            return out

        metrics = []
        # TOKENS_LIMIT: unit=3 是 5h 窗口, unit=6 是周窗口
        five_h, weekly = None, None
        for L in limits:
            if L.get("type") != "TOKENS_LIMIT":
                continue
            unit = L.get("unit")
            pct = L.get("percentage", 0)
            reset_epoch = (L.get("nextResetTime") or 0) / 1000
            reset_str = _human_reset(reset_epoch)
            entry = {"used_pct": float(pct), "reset": reset_str, "reset_at": reset_epoch}
            if unit == 3:
                five_h = entry
            elif unit == 6:
                weekly = entry

        # 固定顺序: 5h 在上、周在下(和 Codex 统一)
        if five_h:
            metrics.append({"label": "5h 窗口", **five_h})
        if weekly:
            metrics.append({"label": "周窗口", **weekly})

        if not metrics:
            out["detail"] = "响应无窗口数据"
            return out

        out["metrics"] = metrics
        out["status"] = "ok"
        out["detail"] = "实时"
    except Exception as e:
        out["detail"] = f"{type(e).__name__}"
    return out


# ───────────────────────── Kimi ─────────────────────────
# Kimi Code (Coding Plan) 用量: 用 KIMI_API_KEY 调
# api.kimi.com/coding/v1/usages。响应含 usage(周窗口) + limits[](5h 窗口),
# limit/used 都是字符串形式的"次数"(总额 100)。

def _kimi_find_key() -> str:
    return _find_key("NotchQuota/kimi",
                     ["KIMI_API_KEY", "KIMI_CN_API_KEY", "KIMI_CODING_API_KEY"])


def _kimi_parse_reset(reset_time: str) -> float:
    """ISO 时间字符串 → epoch 秒。失败返回 0。"""
    try:
        dt = datetime.fromisoformat(reset_time.replace("Z", "+00:00"))
        return dt.timestamp()
    except Exception:
        return 0


def _kimi_ratio_metric(label: str, entry: dict) -> dict | None:
    """解析新版 usages.{limit_5h,limit_month_total} 字段(used_ratio + reset_time)。"""
    import math
    if not isinstance(entry, dict):
        return None
    raw_ratio = entry.get("used_ratio")
    if isinstance(raw_ratio, bool) or raw_ratio is None:
        return None
    try:
        ratio = float(raw_ratio)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(ratio) or ratio < 0:
        return None
    reset_at = _kimi_parse_reset(str(entry.get("reset_time") or ""))
    return {
        "label": label,
        "used_pct": round(ratio * 100, 2),
        "reset_at": reset_at,
        "reset": _human_reset(reset_at),
    }


def _kimi_legacy_pct(d: dict) -> float:
    """旧版 limits/usage 字段兼容:优先读 used,缺失时用 limit - remaining 推算。"""
    try:
        limit = float(d.get("limit") or 0)
        if limit <= 0:
            return 0.0
        if d.get("used") is not None:
            used = float(d.get("used") or 0)
        elif d.get("remaining") is not None:
            used = max(0.0, limit - float(d.get("remaining") or 0))
        else:
            used = 0.0
        return round(max(0.0, used) / limit * 100, 2)
    except (TypeError, ValueError):
        return 0.0


def _kimi_metrics(data: dict) -> list[dict]:
    """优先读新版 usages(5h + 月总量),旧版账户降级读 limits/usage(5h + 周)。"""
    metrics = []
    usages = data.get("usages") if isinstance(data.get("usages"), dict) else {}

    five_h = _kimi_ratio_metric("5h 窗口", usages.get("limit_5h"))
    if five_h is None:
        for L in data.get("limits", []) or []:
            detail = L.get("detail") or {}
            if not detail:
                continue
            reset_at = _kimi_parse_reset(detail.get("resetTime", ""))
            five_h = {
                "label": "5h 窗口",
                "used_pct": _kimi_legacy_pct(detail),
                "reset_at": reset_at,
                "reset": _human_reset(reset_at),
            }
            break
    if five_h is not None:
        metrics.append(five_h)

    month_entry = usages.get("limit_month_total") or usages.get("limit_month_code")
    period = _kimi_ratio_metric("月窗口", month_entry)
    if period is None:
        usage = data.get("usage") or {}
        if usage:
            reset_at = _kimi_parse_reset(usage.get("resetTime", ""))
            period = {
                "label": "周窗口",
                "used_pct": _kimi_legacy_pct(usage),
                "reset_at": reset_at,
                "reset": _human_reset(reset_at),
            }
    if period is not None:
        metrics.append(period)
    return metrics


def probe_kimi() -> dict:
    """Kimi Code (Coding Plan) 5h 与月/周窗口用量。"""
    out = {
        "id": "kimi", "name": "Kimi", "plan": "Coding Plan",
        "status": "error", "detail": "", "metrics": [],
        "url": "https://www.kimi.com/code/console",
    }
    try:
        key = _kimi_find_key()
        if not key:
            out["detail"] = "未配置 Kimi key(请写入 keys.env)"
            return out

        import urllib.request, urllib.error
        req = urllib.request.Request(
            "https://api.kimi.com/coding/v1/usages",
            headers={
                "Authorization": f"Bearer {key}",
                "User-Agent": "KimiCLI/1.6",
                "Accept": "application/json",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=15) as r:
                data = json.loads(r.read())
        except urllib.error.HTTPError as e:
            code = e.code
            if code == 401:
                out["detail"] = "key 无效(需 Kimi Code 的 sk-kimi- 密钥)"
            else:
                out["detail"] = f"HTTP {code}"
            return out
        except urllib.error.URLError:
            out["detail"] = "网络波动"
            return out

        metrics = _kimi_metrics(data)

        # 会员等级
        level = (data.get("user", {}).get("membership", {}) or {}).get("level", "")
        if level:
            out["plan"] = f"Coding {level.replace('LEVEL_', '').capitalize()}"

        out["metrics"] = metrics
        out["status"] = "ok"
        out["detail"] = "实时"
    except Exception as e:
        out["detail"] = f"{type(e).__name__}"
    return out


# ─────────────────────── DeepSeek ───────────────────────
# DeepSeek 是按量付费,没有套餐用量比例,只有账户余额。
# 官方 API 不提供历史消费流水,本机按自然月记录余额下降增量来统计本月消费,
# 可在 ~/.config/quotaisle/keys.env 选填 DEEPSEEK_MONTH_BASELINE=YYYY-MM:金额 作为当月初始基线。
# 国内直连、请求轻量,无需缓存/退避(和 Z.AI/Kimi 同级)。

_DEEPSEEK_LEDGER = Path(HOME, ".cache", "notchquota_deepseek_ledger.json")


def _deepseek_find_key() -> str:
    return _find_key("NotchQuota/deepseek", ["DEEPSEEK_API_KEY", "DEEPSEEK_KEY"])


def _deepseek_month_baseline(month_key: str) -> float:
    """读取 keys.env(或环境变量)中对应自然月的初始消费基线,格式: YYYY-MM:金额。"""
    import math

    raw = os.environ.get("DEEPSEEK_MONTH_BASELINE", "").strip()
    if not raw:
        pat = re.compile(r'^\s*DEEPSEEK_MONTH_BASELINE\s*=\s*["\']?([^"\'#\r\n]+)')
        try:
            with _config_file("keys.env").open(encoding="utf-8") as f:
                for line in f:
                    m = pat.match(line)
                    if m:
                        raw = m.group(1).strip()
                        break
        except OSError:
            return 0.0

    if not raw or ":" not in raw:
        return 0.0
    cfg_month, _, cfg_amount = raw.partition(":")
    if cfg_month.strip() != month_key:
        return 0.0
    try:
        amount = float(cfg_amount.strip())
    except ValueError:
        return 0.0
    if not math.isfinite(amount) or amount < 0:
        return 0.0
    return round(amount, 4)


def _deepseek_record_month_usage(total_balance: float, currency: str,
                                 now_dt: datetime | None = None) -> dict:
    """按自然月维护余额快照账本:余额下降计入消费,余额上升视为充值/赠送不冲减消费。"""
    import math
    import tempfile

    now_dt = now_dt or datetime.now()
    month_key = now_dt.strftime("%Y-%m")
    now_ts = now_dt.timestamp()

    spent = 0.0
    started_at = now_ts

    try:
        ledger = json.loads(_DEEPSEEK_LEDGER.read_text(encoding="utf-8"))
        if (isinstance(ledger, dict)
                and ledger.get("month") == month_key
                and ledger.get("currency") == currency):
            prev_total = ledger.get("last_total")
            prev_spent = ledger.get("spent", 0.0)
            prev_started = ledger.get("started_at", now_ts)
            if (type(prev_total) in (int, float) and math.isfinite(prev_total)
                    and type(prev_spent) in (int, float) and math.isfinite(prev_spent)
                    and prev_spent >= 0):
                spent = float(prev_spent)
                if total_balance < prev_total:
                    spent = round(spent + (float(prev_total) - total_balance), 4)
                if (type(prev_started) in (int, float)
                        and math.isfinite(prev_started)
                        and 0 < prev_started <= now_ts):
                    started_at = float(prev_started)
    except (OSError, ValueError, TypeError):
        pass

    payload = {
        "month": month_key,
        "currency": currency,
        "last_total": round(total_balance, 4),
        "spent": round(spent, 4),
        "started_at": started_at,
        "updated_at": now_ts,
    }
    try:
        _DEEPSEEK_LEDGER.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=_DEEPSEEK_LEDGER.parent) as directory:
            staged = Path(directory, "ledger.json")
            staged.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
            staged.chmod(0o600)
            staged.replace(_DEEPSEEK_LEDGER)
    except OSError:
        pass

    baseline = _deepseek_month_baseline(month_key)
    try:
        started_dt = datetime.fromtimestamp(started_at)
    except (OSError, OverflowError, ValueError):
        started_dt = now_dt
    tracked_days = max(1, (now_dt.date() - started_dt.date()).days + 1)
    month_complete = (
        (started_dt.year == now_dt.year
         and started_dt.month == now_dt.month
         and started_dt.day == 1)
        or baseline > 0
    )

    return {
        "month": month_key,
        "month_spent": round(spent + baseline, 2),
        "tracked_days": tracked_days,
        "month_complete": month_complete,
    }


def probe_deepseek() -> dict:
    """查 DeepSeek API 账户余额(按量付费,无套餐用量)并附带本机自然月消费统计。
    balance 字段交给 Swift 渲染专属的余额与月预算卡片。"""
    out = {
        "id": "deepseek", "name": "DeepSeek", "plan": "按量付费",
        "status": "error", "detail": "", "metrics": [],
        "url": "https://platform.deepseek.com/usage",
        "balance": None,
    }
    try:
        key = _deepseek_find_key()
        if not key:
            out["detail"] = "未配置 DeepSeek key(请写入 keys.env)"
            return out

        import urllib.request, urllib.error
        req = urllib.request.Request(
            "https://api.deepseek.com/user/balance",
            headers={"Authorization": f"Bearer {key}", "Accept": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=15) as r:
                data = json.loads(r.read())
        except urllib.error.HTTPError as e:
            code = e.code
            out["detail"] = "key 无效" if code == 401 else f"HTTP {code}"
            return out
        except urllib.error.URLError:
            out["detail"] = "网络波动"
            return out

        infos = data.get("balance_infos") or []
        if not infos:
            out["detail"] = "无余额信息"
            return out
        info = infos[0]
        currency = info.get("currency", "CNY")
        total_str = info.get("total_balance", "0")
        balance = {
            "currency": currency,
            "total": total_str,
            "granted": info.get("granted_balance", "0"),
            "topped_up": info.get("topped_up_balance", "0"),
            "is_available": data.get("is_available", True),
        }
        try:
            total_val = float(total_str)
        except (TypeError, ValueError):
            total_val = None
        if total_val is not None:
            balance.update(_deepseek_record_month_usage(total_val, currency))
        out["balance"] = balance
        out["status"] = "ok"
        out["detail"] = "实时"
    except Exception as e:
        out["detail"] = f"{type(e).__name__}"
    return out


# ─────────────────── OpenCode Go ───────────────────
# OpenCode Go 是 $10/月的订阅计划,提供 5h 滚动($12)、周($30)、月($60) 三个用量窗口。
# 没有公开 API,通过 workspace ID + auth cookie 抓取网页控制台提取用量。
#
# 配置: ~/.config/quotaisle/opencode_go.json
# {
#   "workspaceId": "wrk_xxxxxxxxxxxxxxxxxxxxxxxx",
#   "authCookie": "Fe26.2**..."
# }

def _go_read_config() -> dict:
    """读取 OpenCode Go 配置(workspaceId + authCookie)。"""
    try:
        with _config_file("opencode_go.json").open() as config:
            return json.load(config)
    except Exception:
        pass
    return {}


def _go_parse_usage(html: str) -> list[dict] | None:
    """从 SolidJS SSR 页面提取 rolling/weekly/monthly 用量。"""
    # 查找 go 充值数据中的用量字段
    # 格式: rollingUsage:$R[N]={status:"ok",resetInSec:18000,usagePercent:0}
    import re as _re

    windows = {}
    for label, key in [("5h 窗口", "rollingUsage"), ("周窗口", "weeklyUsage"),
                       ("月窗口", "monthlyUsage")]:
        m = _re.search(
            rf'{key}:\$R\[\d+\]=\{{status:"([^"]+)",resetInSec:(\d+),usagePercent:([\d.]+)}}',
            html)
        if not m:
            continue
        status, reset_sec, pct = m.group(1), int(m.group(2)), float(m.group(3))
        if status != "ok":
            continue
        windows[label] = {
            "used_pct": round(pct, 1),
            "reset": _human_reset(time.time() + reset_sec) if reset_sec else "",
            "reset_at": time.time() + reset_sec if reset_sec else 0,
        }
    if not windows:
        return None

    metrics = []
    for label in ("5h 窗口", "周窗口", "月窗口"):
        if label in windows:
            metrics.append({"label": label, **windows[label]})
    return metrics


def probe_opencode_go() -> dict:
    """抓取 OpenCode Go 用量面板,返回 5h/周/月 三个窗口用量。"""
    out = {
        "id": "opencode-go", "name": "OpenCode Go", "plan": "Go",
        "status": "error", "detail": "", "metrics": [],
        "url": "https://opencode.ai/",
    }
    config = _go_read_config()
    workspace_id = config.get("workspaceId") or os.environ.get("OPENCODE_GO_WORKSPACE_ID", "")
    auth_cookie = config.get("authCookie") or os.environ.get("OPENCODE_GO_AUTH_COOKIE", "")

    if not workspace_id:
        out["detail"] = "未配置 workspace ID(请设置 ~/.config/quotaisle/opencode_go.json)"
        return out
    if not auth_cookie:
        out["detail"] = "未配置 auth cookie(请设置 ~/.config/quotaisle/opencode_go.json)"
        return out

    import urllib.request, urllib.error
    try:
        url = f"https://opencode.ai/workspace/{workspace_id}/go"
        out["url"] = url
        req = urllib.request.Request(
            url,
            headers={
                "Cookie": f"auth={auth_cookie}",
                "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)",
                "Accept": "text/html,application/xhtml+xml",
            },
        )
        with urllib.request.urlopen(req, timeout=15) as r:
            html = r.read().decode("utf-8", errors="replace")

        metrics = _go_parse_usage(html)
        if metrics:
            out["metrics"] = metrics
            out["status"] = "ok"
            out["detail"] = "实时"
        else:
            out["detail"] = "未找到用量数据(页面结构可能已变化)"
    except urllib.error.HTTPError as e:
        if e.code == 302:
            out["detail"] = "auth cookie 已过期,请重新获取"
        else:
            out["detail"] = f"HTTP {e.code}"
    except urllib.error.URLError:
        out["detail"] = "网络波动"
    except Exception as e:
        out["detail"] = f"{type(e).__name__}"
    return out


# ─────────────────────── Cursor ───────────────────────
# Cursor Pro 用量:从 Cursor 客户端本地存储(state.vscdb)读 accessToken,
# 调 DashboardService/GetCurrentPeriodUsage 取当前账单周期的分项配额与按需消费。
# token 由 Cursor 客户端自动轮换并写回 vscdb,probe 每次运行重读即可,零配置。
# 该接口是 Cursor 客户端自己状态栏/设置页在用的,调用频率风险低,5 分钟轻缓存即可。

_CURSOR_DB = os.path.join(HOME, "Library", "Application Support", "Cursor",
                          "User", "globalStorage", "state.vscdb")
_CURSOR_CACHE = os.path.join(HOME, ".cache", "notchquota_cursor.json")
_CURSOR_TTL = 300          # 层1: 轻缓存 5 分钟(同 Codex)
_CURSOR_CACHE_VERSION = 3
_CURSOR_SPENDING_URL = "https://cursor.com/dashboard/spending"
_CURSOR_API_BASE = "https://api2.cursor.sh/aiserver.v1.DashboardService/"


def _cursor_read_kv(*keys: str) -> dict:
    """只读模式打开 Cursor 的 state.vscdb,一次取多个 cursorAuth/* 键。
    WAL 允许并发读;偶发 database is locked 时重试一次,仍失败则返回 {}。"""
    if not os.path.exists(_CURSOR_DB):
        return {}
    import sqlite3
    uri = "file:" + _CURSOR_DB + "?mode=ro"
    placeholders = ",".join("?" for _ in keys)
    for attempt in range(2):
        try:
            conn = sqlite3.connect(uri, uri=True, timeout=5)
            try:
                rows = conn.execute(
                    f"SELECT key, value FROM ItemTable WHERE key IN ({placeholders})",
                    [f"cursorAuth/{k}" for k in keys],
                ).fetchall()
                return {k.split("/", 1)[1]: (v or "") for k, v in rows}
            finally:
                conn.close()
        except sqlite3.OperationalError:
            if attempt == 0:
                time.sleep(0.5)
                continue
            return {}
        except Exception:
            return {}
    return {}


def _cursor_jwt_exp(token: str) -> float:
    """解码 JWT payload 取 exp(秒)。失败返回 0(交给服务端判定)。"""
    try:
        parts = token.split(".")
        if len(parts) != 3:
            return 0
        payload = parts[1] + "=" * (-len(parts[1]) % 4)
        data = json.loads(base64.urlsafe_b64decode(payload))
        return float(data.get("exp") or 0)
    except Exception:
        return 0


def _cursor_metrics_from_usage(data: dict) -> list:
    """把 Cursor spending 页使用的分项字段转换为统一指标。

    planUsage.totalSpend / limit 是旧版金额口径，受赠送额度与不同模型桶影响，
    并不等于当前 spending 页的配额进度。页面实际分别展示
    autoPercentUsed(Cursor Models) 与 apiPercentUsed(Other Models)。
    """
    metrics = []
    plan_usage = data.get("planUsage") or {}
    try:
        cycle_end = float(data.get("billingCycleEnd") or 0) / 1000
    except (TypeError, ValueError):
        cycle_end = 0
    reset = _human_reset(cycle_end)

    for label, field in (("Cursor 模型", "autoPercentUsed"),
                         ("其他模型", "apiPercentUsed")):
        value = plan_usage.get(field)
        if value is None:
            continue
        try:
            used_pct = max(0.0, float(value))
        except (TypeError, ValueError):
            continue
        metric = {"label": label, "used_pct": round(used_pct, 1)}
        if reset:
            metric["reset"] = reset
            metric["reset_at"] = cycle_end
        metrics.append(metric)

    # 按需消费是独立的付费上限，不能与上面的套餐配额合并。
    spend_limit_usage = data.get("spendLimitUsage") or {}
    try:
        individual_limit = max(0.0, float(
            spend_limit_usage.get("individualLimit") or 0))
        individual_remaining = max(0.0, float(
            spend_limit_usage.get("individualRemaining") or 0))
    except (TypeError, ValueError):
        individual_limit = 0
        individual_remaining = 0
    if individual_limit > 0:
        individual_used = min(individual_limit,
                              max(0.0, individual_limit - individual_remaining))
        metrics.append({
            "label": "按需消费",
            "text": f"${individual_used / 100:.2f} / ${individual_limit / 100:.2f}",
        })
    return metrics


def _probe_cursor_fresh() -> dict:
    """实际调 Cursor 后端取实时用量(无门控)。"""
    out = {
        "id": "cursor", "name": "Cursor", "plan": "Cursor",
        "status": "error", "detail": "", "metrics": [],
        "url": _CURSOR_SPENDING_URL,
    }
    try:
        kv = _cursor_read_kv("accessToken", "stripeMembershipType",
                             "stripeSubscriptionStatus")
        token = (kv.get("accessToken") or "").strip()
        if not token:
            out["detail"] = "未找到 Cursor 凭证(请先登录 Cursor)"
            return out

        membership = (kv.get("stripeMembershipType") or "").strip()
        if membership:
            out["plan"] = membership.capitalize()
        sub_status = (kv.get("stripeSubscriptionStatus") or "").strip()
        if sub_status and sub_status != "active":
            out["plan"] += f" · {sub_status}"

        # 本地预检 JWT 有效期,过期就不必发请求了(打开一次 Cursor 即会自动轮换)
        exp = _cursor_jwt_exp(token)
        if exp and exp < _now():
            out["detail"] = "token 已过期(请打开一次 Cursor 刷新登录)"
            return out

        import urllib.request, urllib.error
        req = urllib.request.Request(
            _CURSOR_API_BASE + "GetCurrentPeriodUsage",
            data=b"{}", method="POST",
            headers={
                "Authorization": f"Bearer {token}",
                "Content-Type": "application/json",
                "Accept": "application/json",
            })
        try:
            with urllib.request.urlopen(req, timeout=15) as r:
                data = json.loads(r.read())
        except urllib.error.HTTPError as e:
            if e.code in (401, 403):
                out["detail"] = "token 失效(请打开一次 Cursor 刷新登录)"
            else:
                out["detail"] = f"HTTP {e.code}"
            return out
        except urllib.error.URLError:
            out["detail"] = "网络波动"
            return out

        metrics = _cursor_metrics_from_usage(data)

        if not metrics:
            out["detail"] = "无可用指标(可能未开启用量统计)"
            return out
        out["metrics"] = metrics
        out["status"] = "ok"
        out["detail"] = "实时"
    except Exception as e:
        out["detail"] = f"{type(e).__name__}"
    return out


def probe_cursor() -> dict:
    """Cursor Pro 用量,带 5 分钟轻缓存(同 Codex 层1)。
    强制刷新(展开面板)时跳过缓存。"""
    forced = os.environ.get("NOTCHQUOTA_FORCE") == "1"
    if not forced:
        try:
            if os.path.exists(_CURSOR_CACHE):
                age = _now() - os.path.getmtime(_CURSOR_CACHE)
                if age < _CURSOR_TTL:
                    with open(_CURSOR_CACHE) as cache_file:
                        d = json.load(cache_file)
                    # 显式版本避免升级后短暂复用旧金额口径或缺少新增指标。
                    if (d.get("status") == "ok" and
                            d.get("_cache_version") == _CURSOR_CACHE_VERSION):
                        d.pop("_cache_version", None)
                        d.setdefault("sampledAt", _now() - age)
                        d["detail"] = f"缓存{int(age/60)}m"
                        return d
        except Exception:
            pass

    result = _probe_cursor_fresh()
    if result.get("status") == "ok":
        result["sampledAt"] = _now()
        try:
            os.makedirs(os.path.dirname(_CURSOR_CACHE), exist_ok=True)
            cached = dict(result)
            cached["_cache_version"] = _CURSOR_CACHE_VERSION
            with open(_CURSOR_CACHE, "w") as cache_file:
                json.dump(cached, cache_file, ensure_ascii=False)
        except Exception:
            pass
    return result

# ─────────────────────── Antigravity ───────────────────────
# Antigravity 的本地 Language Server 提供只读 Connect RPC 接口。
# 新版 Hub 把 CSRF token 放在进程环境中，旧版放在命令行参数中；
# 凭证只用于 127.0.0.1 请求，不写缓存，也不随结果输出。

_ANTIGRAVITY_URL = "https://antigravity.google.com/remote?settingsOpen=true&settingsScreen=Models&authuser=1"
_ANTIGRAVITY_SERVICE = "exa.language_server_pb.LanguageServerService"
_ANTIGRAVITY_CACHE = Path(HOME, ".cache", "notchquota_antigravity.json")


def _antigravity_arg(args: list[str], name: str) -> str:
    """同时支持 --flag value 和 --flag=value 两种进程参数。"""
    flag = "--" + name
    for index, arg in enumerate(args):
        if arg == flag and index + 1 < len(args):
            return args[index + 1]
        if arg.startswith(flag + "="):
            return arg.split("=", 1)[1]
    return ""


def _antigravity_servers() -> list[dict]:
    """找到桌面版 Antigravity 的 Language Server，避免误匹配 CLI/IDE 进程。"""
    import shlex
    try:
        result = subprocess.run(
            ["ps", "-ax", "-o", "pid=,command="],
            capture_output=True, text=True, timeout=5,
        )
    except Exception:
        return []

    servers = []
    for line in result.stdout.splitlines():
        pid_text, _, command = line.strip().partition(" ")
        if not pid_text.isdigit():
            continue
        try:
            args = shlex.split(command)
        except ValueError:
            continue
        if not args or not re.search(r"(^|/)language_server(?:_[^/]+)?$", args[0]):
            continue
        if _antigravity_arg(args, "app_data_dir") != "antigravity":
            continue

        token = _antigravity_arg(args, "csrf_token")
        if not token:
            # Hub 2.34+/2.38 不再通过 argv 传 token，只暴露这个环境变量。
            try:
                environment = subprocess.run(
                    ["ps", "eww", "-p", pid_text, "-o", "command="],
                    capture_output=True, text=True, timeout=5,
                ).stdout
                env_args = shlex.split(environment)
            except (OSError, ValueError, subprocess.SubprocessError):
                env_args = []
            prefix = "ANTIGRAVITY_SERVER_CSRF_TOKEN="
            token = next((arg[len(prefix):] for arg in env_args
                          if arg.startswith(prefix)), "")

        version = _antigravity_arg(args, "override_ide_version") or "unknown"
        extension_port = _antigravity_arg(args, "extension_server_port")
        servers.append({
            "pid": int(pid_text),
            "token": token,
            "version": version,
            "extension_port": int(extension_port) if extension_port.isdigit() else 0,
            "extension_token": _antigravity_arg(args, "extension_server_csrf_token"),
        })
    return servers


def _antigravity_listening_ports(pid: int) -> list[int]:
    """只枚举目标进程在回环地址上监听的端口。"""
    try:
        result = subprocess.run(
            ["lsof", "-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", str(pid)],
            capture_output=True, text=True, timeout=5,
        )
    except Exception:
        return []
    ports = []
    for line in result.stdout.splitlines():
        match = re.search(r"TCP (?:127\.0\.0\.1|localhost|\[::1\]|\*):(\d+) \(LISTEN\)", line)
        if match:
            port = int(match.group(1))
            if port not in ports:
                ports.append(port)
    return ports


def _antigravity_post(port: int, endpoint: str, token: str, version: str,
                      scheme: str = "https") -> dict:
    """调用本机 Connect RPC；自签名证书仅在这个固定回环地址上放宽校验。"""
    import ssl
    import urllib.request
    body = json.dumps({
        "metadata": {
            "ideName": "antigravity",
            "extensionName": "antigravity",
            "ideVersion": version,
            "locale": "en",
        },
    }).encode()
    request = urllib.request.Request(
        f"{scheme}://127.0.0.1:{port}/{_ANTIGRAVITY_SERVICE}/{endpoint}",
        data=body, method="POST",
        headers={
            "Content-Type": "application/json",
            "Accept": "application/json",
            "Connect-Protocol-Version": "1",
            "X-Codeium-Csrf-Token": token,
            "User-Agent": f"antigravity/{version}",
        },
    )
    context = ssl._create_unverified_context() if scheme == "https" else None
    with urllib.request.urlopen(request, timeout=4, context=context) as response:
        data = json.load(response)
    if not isinstance(data, dict):
        raise ValueError("Antigravity 返回格式无效")
    return data


def _antigravity_reset(value) -> float:
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return float(value)
    if not isinstance(value, str) or not value:
        return 0
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        try:
            return float(value)
        except ValueError:
            return 0


def _antigravity_metric(label: str, remaining, reset_value) -> dict | None:
    if isinstance(remaining, bool) or not isinstance(remaining, (int, float)):
        return None
    if not 0 <= remaining <= 1:
        return None
    reset_at = _antigravity_reset(reset_value)
    if reset_at <= 0:
        reset_at = 0
    metric = {
        "label": label,
        "used_pct": round((1 - remaining) * 100, 1),
        "reset_at": reset_at,
        "reset": _human_reset(reset_at),
    }
    return metric


def _antigravity_family(value: str) -> str:
    lowered = value.lower()
    if "gemini" in lowered or "orchestrator" in lowered:
        return "gemini"
    if "claude" in lowered or "gpt" in lowered:
        return "claude-gpt"
    return "other:" + value


def _antigravity_family_label(family: str) -> str:
    if family == "gemini":
        return "Gemini"
    if family == "claude-gpt":
        return "Claude/GPT"
    return family.removeprefix("other:") or "模型"


def _antigravity_window(bucket: dict) -> str:
    window = str(bucket.get("window") or "").lower()
    bucket_id = str(bucket.get("bucketId") or bucket.get("id") or "").lower()
    display = str(bucket.get("displayName") or bucket.get("name") or "").lower()
    if window in ("5h", "session", "five_hour") or "5h" in bucket_id or "five hour" in display:
        return "5h"
    if window in ("weekly", "week", "7d") or "weekly" in bucket_id or "weekly" in display:
        return "weekly"
    return "other:" + (bucket_id or display)


def _antigravity_summary_pools(data: dict) -> dict[tuple[str, str], dict]:
    """解析新版四共享池；同时兼容 remainingFraction 的两种包装方式。"""
    payload = data.get("response") or data.get("summary") or data
    pools = {}
    for group in payload.get("groups") or []:
        if not isinstance(group, dict):
            continue
        group_name = str(group.get("displayName") or group.get("name") or "模型")
        family = _antigravity_family(group_name)
        for bucket in group.get("buckets") or []:
            if not isinstance(bucket, dict) or bucket.get("disabled"):
                continue
            remaining = bucket.get("remainingFraction")
            if remaining is None:
                remaining = bucket.get("remaining_fraction")
            wrapped = bucket.get("remaining") or {}
            if remaining is None:
                remaining = wrapped.get("remainingFraction")
            if remaining is None and wrapped.get("case") == "remainingFraction":
                remaining = wrapped.get("value")
            window = _antigravity_window(bucket)
            suffix = {"5h": "5h", "weekly": "周"}.get(
                window, str(bucket.get("displayName") or bucket.get("name") or "额度"))
            metric = _antigravity_metric(
                f"{_antigravity_family_label(family)} · {suffix}",
                remaining, bucket.get("resetTime") or bucket.get("reset_time"),
            )
            if metric:
                pools[(family, window)] = metric
    return pools


def _antigravity_model_pools(data: dict) -> dict[tuple[str, str], dict]:
    """旧接口按模型变体返回；同系列取余量最低值，避免卡片被几十个变体刷屏。"""
    status = data.get("userStatus") or {}
    configs = (status.get("cascadeModelConfigData") or {}).get("clientModelConfigs") or []
    candidates = {}
    for config in configs:
        if not isinstance(config, dict):
            continue
        quota = config.get("quotaInfo") or {}
        remaining = quota.get("remainingFraction")
        if isinstance(remaining, bool) or not isinstance(remaining, (int, float)) \
                or not 0 <= remaining <= 1:
            continue
        label = str(config.get("label") or (config.get("modelOrAlias") or {}).get("model") or "模型")
        family = _antigravity_family(label)
        candidates.setdefault(family, []).append((remaining, quota.get("resetTime"), label))

    pools = {}
    for family, rows in candidates.items():
        remaining, reset, label = min(rows, key=lambda row: row[0])
        display = _antigravity_family_label(family) if not family.startswith("other:") else label
        metric = _antigravity_metric(f"{display} · 5h", remaining, reset)
        if metric:
            pools[(family, "5h")] = metric
    return pools


def _antigravity_metrics(summary: dict, status: dict) -> list[dict]:
    pools = _antigravity_summary_pools(summary)
    # 部分 Hub 版本的汇总接口会把已使用的 5h 池误报为满额；
    # GetUserStatus 是 IDE 用量页同源的按模型数据，5h 窗口优先采用它。
    pools.update(_antigravity_model_pools(status))
    order = [
        ("gemini", "5h"), ("gemini", "weekly"),
        ("claude-gpt", "5h"), ("claude-gpt", "weekly"),
    ]
    metrics = [pools.pop(key) for key in order if key in pools]
    metrics.extend(pools.values())
    return metrics


def _antigravity_plan(status: dict) -> str:
    user_status = status.get("userStatus") or {}
    plan_info = (user_status.get("planStatus") or {}).get("planInfo") or {}
    user_tier = user_status.get("userTier")
    tier_name = user_tier.get("name") if isinstance(user_tier, dict) else user_tier
    plan = plan_info.get("planName") or tier_name or ""
    cleaned = str(plan).replace("TEAMS_TIER_", "").replace("USER_TIER_", "").strip()
    return (cleaned.title() if cleaned.isupper() else cleaned) or "Antigravity"


def _probe_antigravity_local() -> dict:
    out = {
        "id": "antigravity", "name": "Antigravity", "plan": "Antigravity",
        "status": "error", "detail": "", "metrics": [], "url": _ANTIGRAVITY_URL,
    }
    try:
        servers = _antigravity_servers()
        if not servers:
            out["detail"] = "未检测到运行中的 Antigravity"
            return out

        import urllib.error
        saw_token = False
        last_error = "无法连接 Antigravity 本地服务"
        for server in servers:
            token = server["token"]
            if not token:
                continue
            saw_token = True
            connections = [(port, "https", token)
                           for port in _antigravity_listening_ports(server["pid"])]
            if server["extension_port"]:
                connections.append((server["extension_port"], "http",
                                    server["extension_token"] or token))
            attempted = set()
            for port, scheme, connection_token in connections:
                if (port, scheme) in attempted:
                    continue
                attempted.add((port, scheme))
                try:
                    status_data = _antigravity_post(
                        port, "GetUserStatus", connection_token, server["version"], scheme)
                    try:
                        summary_data = _antigravity_post(
                            port, "RetrieveUserQuotaSummary", connection_token,
                            server["version"], scheme)
                    except urllib.error.HTTPError as error:
                        # 旧版可能没有汇总 RPC。认证或网络失败时不能用部分指标覆盖上次采样。
                        if error.code not in (404, 501):
                            raise
                        error.close()
                        summary_data = {}
                    metrics = _antigravity_metrics(summary_data, status_data)
                    if not metrics:
                        last_error = "Antigravity 未返回可用额度"
                        continue
                    out.update(
                        plan=_antigravity_plan(status_data), status="ok",
                        detail="本机实时", metrics=metrics, sampledAt=_now(),
                    )
                    return out
                except urllib.error.HTTPError as error:
                    error.close()
                    if error.code in (401, 403):
                        last_error = "本地认证失败(请重启 Antigravity)"
                    elif error.code != 404:
                        last_error = f"本地接口 HTTP {error.code}"
                except Exception:
                    pass

        out["detail"] = ("无法读取本地凭证(请重启 Antigravity)"
                         if not saw_token else last_error)
    except Exception as error:
        out["detail"] = type(error).__name__
    return out


def _probe_antigravity_cli() -> dict | None:
    """只使用独立的 usage 子命令。print 模式在静默续期失败时会启动交互登录。"""
    import shutil
    # antigravity 也可能指向桌面启动器。后台只调用官方 CLI 入口 agy。
    path = shutil.which("agy")
    if not path:
        return None

    def run(args: list[str], timeout: int):
        return subprocess.run(
            [path, *args], stdin=subprocess.DEVNULL, capture_output=True, text=True,
            start_new_session=True, timeout=timeout,
        )

    try:
        # 旧版可能把未知子命令当聊天输入。先确认该 CLI 明确提供独立的 usage。
        help_result = run(["--help"], timeout=3)
        commands = (help_result.stdout + help_result.stderr).partition("Available subcommands:")[2]
        if help_result.returncode != 0 or not re.search(r"(?m)^[ \t]+usage[ \t]+\S", commands):
            return None

        result = run(["usage", "--json"], timeout=30)
        if result.returncode != 0:
            return None
        report = json.loads(result.stdout)
        command = report.get("command") or {}
        if report.get("status") != "SUCCESS" or command.get("name") != "usage":
            return None
        metrics = _antigravity_metrics(command.get("data") or {}, {})
        if not metrics:
            return None
        return dict(id="antigravity", name="Antigravity", plan="Antigravity", status="ok",
                    detail="CLI 实时", metrics=metrics, url=_ANTIGRAVITY_URL, sampledAt=_now())
    except (OSError, subprocess.SubprocessError, ValueError, TypeError, AttributeError, OverflowError):
        return None


def _save_antigravity_sample(result: dict) -> None:
    import tempfile
    try:
        _ANTIGRAVITY_CACHE.parent.mkdir(parents=True, exist_ok=True)
        # 被中断的写入不能破坏上一份成功结果。只存额度和采样时间。
        with tempfile.TemporaryDirectory(dir=_ANTIGRAVITY_CACHE.parent) as directory:
            staged = Path(directory, "sample.json")
            sample = {key: result[key] for key in ("plan", "metrics", "sampledAt")}
            staged.write_text(json.dumps(sample, ensure_ascii=False), encoding="utf-8")
            staged.chmod(0o600)
            staged.replace(_ANTIGRAVITY_CACHE)
    except OSError:
        pass


def _antigravity_last_sample() -> dict | None:
    import math
    try:
        sample = json.loads(_ANTIGRAVITY_CACHE.read_text(encoding="utf-8"))
        sampled_at = sample["sampledAt"]
        if type(sampled_at) not in (int, float) or sampled_at <= 0:
            return None
        stamp = datetime.fromtimestamp(sampled_at).strftime("%Y-%m-%d %H:%M")
        metrics = sample["metrics"]
        if not isinstance(sample["plan"], str) or not isinstance(metrics, list) or not metrics:
            return None
        for m in metrics:
            if not (isinstance(m["label"], str) and isinstance(m["reset"], str)
                    and type(m["used_pct"]) in (int, float) and 0 <= m["used_pct"] <= 100
                    and type(m["reset_at"]) in (int, float) and math.isfinite(m["reset_at"])):
                return None
        return dict(plan=sample["plan"], status="ok", metrics=metrics, sampledAt=sampled_at,
                    detail=f"显示上次结果 · {stamp}")
    except (OSError, ValueError, KeyError, TypeError, OverflowError):
        return None


def probe_antigravity() -> dict:
    result = _probe_antigravity_local()
    if result["status"] != "ok":
        result = _probe_antigravity_cli() or result
    if result["status"] == "ok":
        _save_antigravity_sample(result)
    else:
        result["detail"] = "暂不可用"
        result.update(_antigravity_last_sample() or {})
    return result


# ─────────────────────── Grok ───────────────────────
# 本机 Grok 登录写在 ~/.grok/auth.json（可用 GROK_HOME 改目录）。
# 额度接口与 Grok 客户端相同：周/月窗口的 creditUsagePercent 是 0–100 的已用比例。
# 登录态约 6 小时过期，由 Grok 自己刷新；过期时提示打开一次 Grok，不在这里改写凭证。

_GROK_URL = "https://grok.com/dashboard"
_GROK_API = "https://cli-chat-proxy.grok.com/v1"
_GROK_CACHE = Path(HOME, ".cache", "notchquota_grok.json")
_GROK_TTL = 300
_GROK_CACHE_VERSION = 1
_GROK_PLANS = {
    "GrokPro": "Pro",
    "GrokProPlus": "Pro+",
    "SuperGrok": "Super",
    "SuperGrokPlus": "Super+",
    "SuperGrokHeavy": "Heavy",
    "GrokFree": "Free",
    "Free": "Free",
}
_GROK_PRODUCTS = {
    "GrokBuild": "Build",
    "GrokChat": "Chat",
    "GrokImagine": "Imagine",
    "GrokVoice": "Voice",
    "GrokApi": "API",
    "GrokBot": "Bot",
    "Cursor": "Cursor",
}


class _GrokAuthError(Exception):
    pass


class _GrokNetError(Exception):
    pass


def _grok_blank() -> dict:
    return {
        "id": "grok", "name": "Grok", "plan": "Grok",
        "status": "error", "detail": "", "metrics": [],
        "url": _GROK_URL,
    }


def _grok_parse_time(value) -> float:
    if isinstance(value, bool) or value is None:
        return 0
    if isinstance(value, (int, float)):
        number = float(value)
        if number > 10_000_000_000:
            number /= 1000
        return number if number > 0 else 0
    if not isinstance(value, str) or not value:
        return 0
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return 0


def _grok_number(value) -> float | None:
    import math
    if isinstance(value, bool) or value is None:
        return None
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(number):
        return None
    return number


def _grok_window_label(period: str | None) -> str:
    if period in ("weekly", "USAGE_PERIOD_TYPE_WEEKLY"):
        return "周窗口"
    if period in ("monthly", "USAGE_PERIOD_TYPE_MONTHLY"):
        return "月窗口"
    return "用量"


def _grok_plan_name(tier) -> str:
    if not isinstance(tier, str) or not tier.strip():
        return "Grok"
    return _GROK_PLANS.get(tier.strip(), tier.strip())


def _grok_metric(label: str, used, reset_value) -> dict | None:
    used_pct = _grok_number(used)
    if used_pct is None or used_pct < 0:
        return None
    metric = {"label": label, "used_pct": round(used_pct, 2)}
    reset_at = _grok_parse_time(reset_value)
    if reset_at > 0:
        metric["reset_at"] = reset_at
        metric["reset"] = _human_reset(reset_at)
    return metric


def _grok_metrics_from_config(config: dict) -> list[dict]:
    period = config.get("currentPeriod") if isinstance(config.get("currentPeriod"), dict) else {}
    period_type = period.get("type") if isinstance(period.get("type"), str) else None
    reset = period.get("end") or config.get("billingPeriodEnd")
    metrics = []
    window = _grok_metric(_grok_window_label(period_type), config.get("creditUsagePercent"), reset)
    if window:
        metrics.append(window)
    products = config.get("productUsage")
    if isinstance(products, list) and len(products) > 1:
        for item in products:
            if not isinstance(item, dict):
                continue
            name = item.get("product")
            if not isinstance(name, str) or not name.strip():
                continue
            metric = _grok_metric(_GROK_PRODUCTS.get(name, name), item.get("usagePercent"), reset)
            if metric:
                metrics.append(metric)
    return metrics


def _grok_load_token() -> str:
    path = Path(os.environ.get("GROK_HOME") or os.path.join(HOME, ".grok"), "auth.json")
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise _GrokAuthError("未登录 Grok")
    except (OSError, ValueError):
        raise _GrokNetError("凭证读取失败")
    records = []
    if isinstance(data, dict) and isinstance(data.get("key"), str):
        records.append(data)
    elif isinstance(data, dict):
        records.extend(item for item in data.values() if isinstance(item, dict))
    best_token = ""
    best_expiry = -1.0
    for record in records:
        token = record.get("key")
        if not isinstance(token, str) or not token.strip():
            continue
        expiry = _grok_parse_time(record.get("expires_at"))
        if not best_token or expiry >= best_expiry:
            best_token = token.strip()
            best_expiry = expiry
    if not best_token:
        raise _GrokAuthError("未登录 Grok")
    return best_token


def _grok_get(path: str, token: str) -> dict:
    import ssl
    import urllib.error
    import urllib.request
    request = urllib.request.Request(
        _GROK_API + path,
        headers={
            "Authorization": "Bearer " + token,
            "Accept": "application/json",
            "User-Agent": "grok-cli",
        },
    )
    cafile = os.environ.get("SSL_CERT_FILE") or "/etc/ssl/cert.pem"
    context = ssl.create_default_context(cafile=cafile) if os.path.isfile(cafile) else None
    kwargs = {"timeout": 15}
    if context is not None:
        kwargs["context"] = context
    try:
        with urllib.request.urlopen(request, **kwargs) as response:
            body = json.load(response)
    except urllib.error.HTTPError as error:
        error.close()
        if error.code in (401, 403):
            raise _GrokAuthError("登录已过期(请打开一次 Grok)")
        raise _GrokNetError(f"HTTP {error.code}")
    except urllib.error.URLError:
        raise _GrokNetError("网络波动")
    except (TimeoutError, OSError, ValueError):
        raise _GrokNetError("网络波动")
    if not isinstance(body, dict):
        raise _GrokNetError("响应无法解析")
    return body


def _probe_grok_fresh() -> dict:
    out = _grok_blank()
    try:
        token = _grok_load_token()
        billing = _grok_get("/billing?format=credits", token)
        config = billing.get("config") if isinstance(billing.get("config"), dict) else billing
        metrics = _grok_metrics_from_config(config if isinstance(config, dict) else {})
        if not metrics:
            out["detail"] = "暂无用量"
            return out
        plan = "Grok"
        try:
            user = _grok_get("/user?include=subscription", token)
            plan = _grok_plan_name(user.get("subscriptionTier"))
        except _GrokAuthError:
            raise
        except _GrokNetError:
            pass
        out.update(plan=plan, status="ok", detail="实时", metrics=metrics, sampledAt=_now())
    except _GrokAuthError as error:
        out["detail"] = str(error)
    except _GrokNetError as error:
        out["detail"] = str(error)
        out["_fallback"] = True
    return out


def _grok_read_cache(max_age: float | None) -> dict | None:
    try:
        data = json.loads(_GROK_CACHE.read_text(encoding="utf-8"))
        if data.get("status") != "ok" or data.get("_cache_version") != _GROK_CACHE_VERSION:
            return None
        sampled = data.get("sampledAt")
        if isinstance(sampled, (int, float)) and not isinstance(sampled, bool):
            age = _now() - float(sampled)
        else:
            age = _now() - _GROK_CACHE.stat().st_mtime
        if max_age is not None and age >= max_age:
            return None
        data.pop("_cache_version", None)
        data.setdefault("sampledAt", _now() - max(age, 0))
        return data
    except (OSError, ValueError, TypeError):
        return None


def _grok_save_cache(result: dict) -> None:
    import tempfile
    try:
        _GROK_CACHE.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=_GROK_CACHE.parent) as directory:
            staged = Path(directory, "sample.json")
            cached = dict(result)
            cached["_cache_version"] = _GROK_CACHE_VERSION
            staged.write_text(json.dumps(cached, ensure_ascii=False), encoding="utf-8")
            staged.chmod(0o600)
            staged.replace(_GROK_CACHE)
    except OSError:
        pass


def probe_grok() -> dict:
    """Grok 套餐用量。5 分钟内复用上次成功结果；网络失败时继续显示上次结果。"""
    forced = os.environ.get("NOTCHQUOTA_FORCE") == "1"
    if not forced:
        cached = _grok_read_cache(_GROK_TTL)
        if cached:
            age = max(0.0, _now() - float(cached.get("sampledAt") or _now()))
            cached["detail"] = f"缓存{int(age // 60)}m"
            return cached

    result = _probe_grok_fresh()
    fallback = result.pop("_fallback", False)
    if result.get("status") == "ok":
        result["sampledAt"] = result.get("sampledAt") or _now()
        _grok_save_cache(result)
        return result
    if fallback:
        cached = _grok_read_cache(None)
        if cached:
            sampled = cached.get("sampledAt")
            stamp = ""
            if isinstance(sampled, (int, float)) and not isinstance(sampled, bool) and sampled > 0:
                stamp = datetime.fromtimestamp(sampled).strftime("%Y-%m-%d %H:%M")
            cached["detail"] = f"显示上次结果 · {stamp}".rstrip(" ·")
            return cached
    return result


def main():
    from concurrent.futures import ThreadPoolExecutor
    providers = [("codex", probe_codex), ("claude", probe_claude), ("hermes", probe_hermes),
                 ("kimi", probe_kimi), ("deepseek", probe_deepseek),
                 ("opencode-go", probe_opencode_go), ("cursor", probe_cursor),
                 ("grok", probe_grok), ("antigravity", probe_antigravity)]

    def collect(provider):
        key, read = provider
        try:
            result = read()
            if result.get("status") == "ok":
                result.setdefault("sampledAt", _now())
            return result
        except Exception as error:
            return dict(id=key, name=key, plan="", status="error", metrics=[], url="",
                        detail=f"采集失败 · {type(error).__name__}")

    with ThreadPoolExecutor(max_workers=3) as pool:
        result = list(pool.map(collect, providers))
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
