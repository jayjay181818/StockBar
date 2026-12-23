import collections.abc
import time
from datetime import datetime, timedelta, timezone
import sys
import os
import json
import argparse
import urllib.request
import urllib.parse
import urllib.error
import csv
import io
import math
import re
import fcntl
import tempfile
import threading
from contextlib import contextmanager
from functools import lru_cache

RESOURCE_DIRECTORY = os.path.dirname(os.path.abspath(__file__))
if RESOURCE_DIRECTORY not in sys.path:
    sys.path.insert(0, RESOURCE_DIRECTORY)

from stockbar_symbols import normalize_symbol_aliases, resolve_provider_symbol

try:
    import requests
    REQUESTS_AVAILABLE = True
except ImportError:
    requests = None
    REQUESTS_AVAILABLE = False
    print(
        "Warning: python module 'requests' not available; falling back to urllib. Install via `pip3 install requests` for optimal performance.",
        file=sys.stderr,
    )

# Try to import yfinance for real-time data
try:
    import yfinance as yf
    YFINANCE_AVAILABLE = True
except ImportError:
    YFINANCE_AVAILABLE = False
    print("Warning: yfinance not available, falling back to FMP for real-time data", file=sys.stderr)

# Keep the cache injectable so tests and acceptance runs never touch production.
# The app passes STOCKBAR_CACHE_FILE; the default matches the app's cache folder.
DEFAULT_CACHE_FILE = os.path.expanduser("~/Library/Caches/stockbar-cache/quote_cache.json")
LEGACY_CACHE_FILE = os.path.expanduser("~/.stockbar_cache.json")
CACHE_FILE = os.path.expanduser(os.getenv("STOCKBAR_CACHE_FILE") or DEFAULT_CACHE_FILE)


def migrate_legacy_cache(cache_file, default_file=DEFAULT_CACHE_FILE, legacy_file=LEGACY_CACHE_FILE):
    """Move the pre-2.4.5 home-folder cache into the Caches folder once.

    Only applies to the default location, so injected test/acceptance paths
    never read or move the user's real cache. Best effort: a failure simply
    leaves the legacy file in place and the cache starts empty.
    """
    try:
        if os.path.realpath(cache_file) != os.path.realpath(default_file):
            return False
        if os.path.exists(cache_file) or not os.path.isfile(legacy_file):
            return False
        os.makedirs(os.path.dirname(cache_file), exist_ok=True)
        os.replace(legacy_file, cache_file)
        try:
            os.unlink(legacy_file + ".lock")
        except OSError:
            pass
        return True
    except OSError:
        return False


migrate_legacy_cache(CACHE_FILE)
def quote_cache_seconds(raw_value, default=300):
    """Quote cache lifetime; the app lowers it to match short refresh intervals."""
    try:
        value = int(raw_value)
    except (TypeError, ValueError):
        return default
    return min(default, max(15, value))

CACHE_DURATION_SECONDS = quote_cache_seconds(os.getenv("STOCKBAR_QUOTE_CACHE_SECONDS"))
PREV_CLOSE_CACHE_KEY = "_prev_close_cache"
PREV_CLOSE_CACHE_MAX_AGE_SECONDS = 18 * 60 * 60

# API Base URLs
FMP_BASE_URL = "https://financialmodelingprep.com/api/v3"
TWELVE_DATA_BASE_URL = "https://api.twelvedata.com"

SECRET_REDACTION_PATTERNS = [
    (re.compile(r"(?i)([?&](?:apikey|api_key|access_token|token|key)=)(?!\[REDACTED\])[^&\s\"'<>)\]]+"), r"\1[REDACTED]"),
    (re.compile(r"(?i)\b((?:FMP_API_KEY|TWELVE_DATA_API_KEY|API_KEY|TOKEN|ACCESS_TOKEN)\s*[:=]\s*)(?!\[REDACTED\])[^\s,;\"')\]]+"), r"\1[REDACTED]"),
    (re.compile(r"(?i)\b(Authorization\s*[:=]\s*Bearer\s+)(?!\[REDACTED\])[A-Za-z0-9._~+/\-=]+"), r"\1[REDACTED]"),
    (re.compile(r"(?i)\b(Bearer\s+)(?!\[REDACTED\])[A-Za-z0-9._~+/\-=]+"), r"\1[REDACTED]"),
]

def sanitize_log_message(message):
    """Remove credential values before emitting stderr/stdout diagnostics."""
    sanitized = str(message)
    for pattern, replacement in SECRET_REDACTION_PATTERNS:
        sanitized = pattern.sub(replacement, sanitized)
    return re.sub(r"\[REDACTED\]\]+", "[REDACTED]", sanitized)

# Why a quote failed, per symbol, so the app can tell a throttled provider or a dead
# connection from a ticker that has no data. Only provider-wide causes are recorded;
# anything else is reported as NO_DATA.
FAILURE_CAUSES = {}
FAILURE_CONTEXT = threading.local()
FAILURE_PATTERNS = (
    ("RATE_LIMIT", re.compile(r"(?i)\b429\b|too many requests|rate.?limit")),
    ("TIMEOUT", re.compile(r"(?i)timed? ?out")),
    ("NETWORK_ERROR", re.compile(
        r"(?i)connection|name resolution|nodename nor servname|network is unreachable|"
        r"max retries|ssl|\b50[0234]\b|could not resolve"
    )),
)

FAILURE_MESSAGES = {
    "RATE_LIMIT": "The data provider is rate limiting requests ({symbol})",
    "TIMEOUT": "The quote request for {symbol} timed out",
    "NETWORK_ERROR": "The data provider could not be reached ({symbol})",
    "NO_DATA": "No data received for {symbol}",
}

def classify_failure(message):
    text = str(message)
    for code, pattern in FAILURE_PATTERNS:
        if pattern.search(text):
            return code
    return None

def note_failure(message):
    """Remember the first provider-wide cause logged while fetching the current symbol."""
    symbol = getattr(FAILURE_CONTEXT, "symbol", None)
    if symbol is None or symbol in FAILURE_CAUSES:
        return
    code = classify_failure(message)
    if code is not None:
        FAILURE_CAUSES[symbol] = code

def log_error(message):
    sanitized = sanitize_log_message(message)
    note_failure(sanitized)
    print(sanitized, file=sys.stderr)

def get_config():
    """Read the entire configuration file"""
    candidate_paths = []
    configured_path = os.getenv("STOCKBAR_CONFIG_FILE")
    if configured_path:
        candidate_paths.append(configured_path)

    # The app always names its config file. Only a run by hand, with no file
    # named, looks in the usual places; a file dropped in the home folder must
    # not be able to supply keys or symbol aliases to the app.
    if not configured_path:
        home_dir = os.path.expanduser("~")
        candidate_paths.extend([
            os.path.join(home_dir, "Library", "Application Support", "com.stockbar", ".stockbar_config.json"),
            os.path.join(home_dir, ".stockbar_config.json"),
        ])

    for config_file in candidate_paths:
        if not config_file:
            continue
        try:
            config_file = os.path.expanduser(config_file)
            if not os.path.isfile(config_file):
                continue
            with open(config_file, 'r') as f:
                return json.load(f)
        except Exception as e:
            log_error(f"Error reading config file: {e}")
            return {}

    return {}

CONFIG = get_config()
RAW_SYMBOL_ALIASES = CONFIG.get("SYMBOL_ALIASES", {}) if isinstance(CONFIG, dict) else {}
SYMBOL_ALIASES = normalize_symbol_aliases(RAW_SYMBOL_ALIASES)

def get_api_key(key_name, env_name=None):
    """Get API key from the environment, else the config file.

    The app keeps the keys in the Keychain and passes them in the environment.
    The file is read for a run by hand, and for a key an earlier version left
    there that the app has not yet moved.
    """
    if env_name:
        env_key = os.getenv(env_name)
        if os.getenv("STOCKBAR_SYNCED_KEYS") == "1":
            # A missing synced key must never revive a local file credential.
            return env_key or ""
        if env_key:
            return env_key
            
    return CONFIG.get(key_name, "")

FMP_API_KEY = get_api_key("FMP_API_KEY", "FMP_API_KEY")
TWELVE_DATA_API_KEY = get_api_key("TWELVE_DATA_API_KEY", "TWELVE_DATA_API_KEY")

cache = {}

def finite_positive_number(value):
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    return number if math.isfinite(number) and number > 0 else None

def has_valid_observation(quote):
    if not isinstance(quote, dict):
        return False

    display_price = finite_positive_number(quote.get('price'))
    regular_price = finite_positive_number(
        quote.get('regularMarketPrice', quote.get('price'))
    )
    timestamp = finite_positive_number(quote.get('timestamp'))
    return display_price is not None and regular_price is not None and timestamp is not None

def is_valid_quote(quote):
    return has_valid_observation(quote) and finite_positive_number(quote.get('previousClose')) is not None

@contextmanager
def cache_lock():
    cache_directory = os.path.dirname(CACHE_FILE) or "."
    os.makedirs(cache_directory, exist_ok=True)
    lock_path = CACHE_FILE + ".lock"
    with open(lock_path, "a+") as lock_file:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)

def load_cache_unlocked():
    if not os.path.isfile(CACHE_FILE):
        return {}
    try:
        with open(CACHE_FILE, "r") as cache_file:
            loaded = json.load(cache_file)
            return loaded if isinstance(loaded, dict) else {}
    except Exception:
        return {}

def save_cache_unlocked(value):
    cache_directory = os.path.dirname(CACHE_FILE) or "."
    file_descriptor, temporary_path = tempfile.mkstemp(
        prefix=".stockbar-cache-",
        suffix=".tmp",
        dir=cache_directory,
    )
    try:
        with os.fdopen(file_descriptor, "w") as temporary_file:
            json.dump(make_json_safe(value), temporary_file, allow_nan=False)
            temporary_file.flush()
            os.fsync(temporary_file.fileno())
        os.replace(temporary_path, CACHE_FILE)
        directory_descriptor = os.open(cache_directory, os.O_RDONLY)
        try:
            os.fsync(directory_descriptor)
        finally:
            os.close(directory_descriptor)
    except Exception:
        try:
            os.unlink(temporary_path)
        except OSError:
            pass
        raise

def comparable_overnight_move(pct):
    # Yahoo's prior regular close is unadjusted. A split can be effective
    # before the feed publishes the action; a large move is ambiguous.
    return isinstance(pct, (int, float)) and math.isfinite(pct) and abs(pct) <= 25


def with_provider_symbol(symbol, quote):
    # Keep the local row identity. Only aliases need an explicit listing on
    # the wire, so older clients and unaliased cache entries remain usable.
    listing = resolve_symbol_alias(symbol)
    return {**quote, "providerSymbol": listing} if listing != symbol else quote


def with_fetch_time(quote, fetched_at):
    """A copy of the quote that says when it was fetched from the provider.

    The app shows this as the time the price was updated. A quote served from
    the cache keeps the time it was first fetched, not the time it was read.
    """
    if not isinstance(quote, dict):
        return quote
    overnight = quote.get("overnight")
    observed = overnight.get("quote") if isinstance(overnight, dict) else None
    if isinstance(observed, dict) and observed.get("changePct") is not None and not comparable_overnight_move(observed["changePct"]):
        # Cache entries may predate the comparison gate. Keep the original
        # observation time and price when reading them.
        quote = {**quote, "overnight": {**overnight, "quote": {**observed, "changePct": None, "closeDate": None}}}
    return {**quote, 'fetchedAt': fetched_at}

def get_cached_quotes(symbols):
    """The cached quotes still fresh enough to use, from one read of the cache file.

    Returns the usable quotes by symbol, each with the time it was fetched, and
    the symbols whose fresh entry is not a valid quote. The caller drops those
    from the cache when it next writes it.
    """
    with cache_lock():
        current_cache = load_cache_unlocked()
    quotes = {}
    unusable = []
    for symbol in symbols:
        entry = current_cache.get(symbol)
        if not isinstance(entry, dict):
            continue
        ts = finite_positive_number(entry.get('timestamp'))
        now = time.time()
        if ts and 0 <= now - ts < CACHE_DURATION_SECONDS:
            raw = entry.get('result')
            # Reassess a legacy or generic cached quote if the session opened
            # during its TTL; otherwise it can bypass the provider's checks.
            listing = resolve_symbol_alias(symbol)
            if not isinstance(raw, dict) or raw.get("providerSymbol", symbol) != listing:
                continue
            zone = market_timezone(listing)
            if isinstance(raw, dict) and raw.get("marketState") == "POST":
                if zone is None or clock_market_state(listing, datetime.fromtimestamp(now, zone)) != "POST":
                    continue
                if raw.get("postMarketPrice") is not None and not valid_post_observation(
                    listing, raw.get("postMarketTime"), raw.get("regularMarketTime"),
                    datetime.fromtimestamp(ts, zone)
                ):
                    continue
            if us_equity_symbol(listing) and zone is not None:
                current_day = overnight_trade_date(datetime.fromtimestamp(now, zone), "us-0400")
                cached_day = overnight_trade_date(datetime.fromtimestamp(ts, zone), "us-0400")
                if current_day != cached_day:
                    continue
            if isinstance(raw, dict) and isinstance(raw.get("overnight"), dict):
                session = raw["overnight"]
                if zone is None or not us_equity_symbol(listing):
                    continue
                day = overnight_trade_date(datetime.fromtimestamp(now, zone), session.get("schedule"))
                if day is None or day.isoformat() != session.get("tradeDate"):
                    continue
            cached_result = apply_previous_close_backfill(symbol, entry.get('result'))
            if is_valid_quote(cached_result):
                quotes[symbol] = with_fetch_time(cached_result, ts)
            else:
                unusable.append(symbol)
    return quotes, unusable

CACHE_ENTRY_MAX_AGE_SECONDS = 7 * 24 * 60 * 60

def prune_cache(current_cache, now=None):
    """Drop entries too old to be used again, so symbols no longer tracked do
    not stay in the cache file for good. Returns the number removed."""
    now = time.time() if now is None else now

    def expired(entry, max_age):
        if not isinstance(entry, dict):
            return True
        ts = entry.get('timestamp')
        return not isinstance(ts, (int, float)) or now - ts > max_age

    removed = 0
    for key in [k for k in current_cache if not str(k).startswith('_')]:
        if expired(current_cache[key], CACHE_ENTRY_MAX_AGE_SECONDS):
            del current_cache[key]
            removed += 1
    prev_cache = current_cache.get(PREV_CLOSE_CACHE_KEY)
    if isinstance(prev_cache, dict):
        for key in [k for k in prev_cache if expired(prev_cache[k], PREV_CLOSE_CACHE_MAX_AGE_SECONDS)]:
            del prev_cache[key]
            removed += 1
    return removed

def update_cache(quotes, drop=(), fetched_at=None):
    """Stores the valid quotes among `quotes` and removes the `drop` symbols.

    One locked read and one atomic write, however many symbols a refresh has.
    Entries other processes stored meanwhile are kept. Nothing is written when
    there is nothing to change. Entries are stamped `fetched_at`, or the current
    time without it. Returns the symbols stored.
    """
    valid = {symbol: quote for symbol, quote in quotes.items() if is_valid_quote(quote)}
    if not valid and not drop:
        return []
    with cache_lock():
        current_cache = load_cache_unlocked()
        prune_cache(current_cache)
        for symbol in drop:
            current_cache.pop(symbol, None)
        now = time.time() if fetched_at is None else fetched_at
        for symbol, quote in valid.items():
            current_cache[symbol] = {
                'timestamp': now,
                'result': make_json_safe(with_provider_symbol(symbol, quote))
            }
        save_cache_unlocked(current_cache)
    return list(valid)

def exchange_today(index, symbol):
    """Current calendar date in the exchange's timezone.

    Bar dates in yfinance history are in the exchange timezone, so comparing
    them with the Mac's local date can treat today's partial bar as complete.
    Prefer the history index timezone; fall back to the symbol's market date.
    """
    tz = getattr(index, 'tz', None)
    if tz is not None:
        try:
            return datetime.now(tz).date()
        except Exception:
            pass
    return datetime.strptime(market_date_for_symbol(symbol), "%Y-%m-%d").date()

EXCHANGE_TIMEZONES = {
    '.L': 'Europe/London', '.LON': 'Europe/London', '.XC': 'Europe/London', '.IL': 'Europe/London',
    '.IR': 'Europe/Dublin', '.PA': 'Europe/Paris', '.AS': 'Europe/Amsterdam', '.BR': 'Europe/Brussels',
    '.LS': 'Europe/Lisbon', '.DE': 'Europe/Berlin', '.F': 'Europe/Berlin', '.MI': 'Europe/Rome',
    '.MC': 'Europe/Madrid', '.SW': 'Europe/Zurich', '.VI': 'Europe/Vienna', '.ST': 'Europe/Stockholm',
    '.CO': 'Europe/Copenhagen', '.OL': 'Europe/Oslo', '.HE': 'Europe/Helsinki', '.WA': 'Europe/Warsaw',
    '.TO': 'America/Toronto', '.V': 'America/Toronto', '.NE': 'America/Toronto', '.MX': 'America/Mexico_City',
    '.SA': 'America/Sao_Paulo', '.AX': 'Australia/Sydney', '.NZ': 'Pacific/Auckland', '.T': 'Asia/Tokyo',
    '.HK': 'Asia/Hong_Kong', '.SS': 'Asia/Shanghai', '.SZ': 'Asia/Shanghai', '.TW': 'Asia/Taipei',
    '.KS': 'Asia/Seoul', '.KQ': 'Asia/Seoul', '.SI': 'Asia/Singapore', '.NS': 'Asia/Kolkata',
    '.BO': 'Asia/Kolkata', '.JO': 'Africa/Johannesburg', '.TA': 'Asia/Jerusalem',
}

def market_timezone_name(symbol):
    """Time zone of the exchange a symbol trades on, from its Yahoo suffix.
    Symbols with no suffix, or one not listed, are taken as New York."""
    upper = symbol.upper()
    dot = upper.rfind('.')
    if dot > 0:
        return EXCHANGE_TIMEZONES.get(upper[dot:], 'America/New_York')
    return 'America/New_York'

def market_timezone(symbol):
    tz_name = market_timezone_name(symbol)
    try:
        from zoneinfo import ZoneInfo
        return ZoneInfo(tz_name)
    except Exception:
        try:
            import pytz
            return pytz.timezone(tz_name)
        except Exception:
            return None

@lru_cache(maxsize=2)
def session_calendar(filename):
    try:
        with open(os.path.join(os.path.dirname(__file__), filename)) as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return {}


def us_session_calendar():
    return session_calendar("us_equity_sessions.json")


def us_equity_symbol(symbol):
    return re.fullmatch(r"[A-Z]{1,6}(?:-[A-Z])?", symbol.upper()) is not None


def us_trading_day(day):
    calendar = us_session_calendar()
    if not calendar.get("firstYear", 9999) <= day.year <= calendar.get("lastYear", 0):
        return None
    return day.weekday() < 5 and day.isoformat() not in calendar["holidays"]


def overnight_trade_date(local, schedule):
    minutes = local.hour * 60 + local.minute
    if minutes >= 21 * 60:
        day = local.date() + timedelta(days=1)
    elif minutes < (240 if schedule == "us-0400" else 235):
        day = local.date()
    else:
        return None
    return day if day.isoformat() >= "2026-12-07" and us_trading_day(day) else None


def prior_us_session(day):
    previous = day - timedelta(days=1)
    while us_trading_day(previous) is False:
        previous -= timedelta(days=1)
    return previous if us_trading_day(previous) else None


def regular_observation_on(timestamp, day, zone):
    value = finite_positive_number(timestamp)
    if value is None or day is None:
        return False
    try:
        local = datetime.fromtimestamp(value, zone)
    except (OverflowError, OSError, ValueError):
        return False
    minute = local.hour * 60 + local.minute
    close = 780 if day.isoformat() in us_session_calendar()["earlyCloses"] else 960
    return local.date() == day and 570 <= minute <= close


def usable_generic_quote_time(symbol, timestamp, now=None):
    """A fallback without session-specific fields cannot promote a night print
    (or the request time) to a regular-session valuation."""
    if not us_equity_symbol(symbol):
        return True
    zone = market_timezone(symbol)
    if zone is None:
        return True
    day = overnight_trade_date(now or datetime.now(zone), "us-0400")
    return day is None or regular_observation_on(timestamp, prior_us_session(day), zone)


def daily_close_on(history, day):
    if day is None:
        return None
    rows = history[history.index.to_series().dt.date == day]
    return None if rows.empty else finite_positive_number(rows.iloc[-1]["Close"])


def yahoo_overnight(symbol, info, daily_hist, local):
    # A listing venue does not identify where the overnight quote traded.
    if not us_equity_symbol(symbol) or info.get("quoteType") not in ("EQUITY", "ETF"):
        return None
    if not any(key in info for key in ("overnightMarketTime", "overnightMarketPrice")) and info.get("marketState") != "OVERNIGHT":
        return None
    if info.get("exchangeTimezoneName") != "America/New_York":
        return None
    venue = info.get("overnightMarketExchange")
    schedule = "us-0400" if venue in ("ARCX", "PCX", "EDGX") else "us-0355"
    day = overnight_trade_date(local, schedule)
    if day is None:
        return None
    session = {"tradeDate": day.isoformat(), "schedule": schedule, "quote": None}
    if any(isinstance(info.get(key), bool) for key in ("overnightMarketPrice", "overnightMarketTime")):
        return session
    price = finite_positive_number(info.get("overnightMarketPrice"))
    stamp = finite_positive_number(info.get("overnightMarketTime"))
    if price is None or stamp is None or stamp > local.timestamp():
        return session
    observed = datetime.fromtimestamp(stamp, local.tzinfo)
    if overnight_trade_date(observed, schedule) != day:
        return session
    # Use precisely the preceding official session, including a shortened day.
    previous = prior_us_session(day)
    close = daily_close_on(daily_hist, previous)
    pct = ((price - close) / close) * 100 if close else None
    comparable = comparable_overnight_move(pct)
    session["quote"] = {
        "price": price, "timestamp": observed.astimezone(timezone.utc).isoformat(),
        "closeDate": previous.isoformat() if comparable else None,
        "changePct": pct if comparable else None,
    }
    return session


def clock_market_state(symbol, now_market):
    """Market state from the exchange's local clock, for when Yahoo reports none.
    London and New York have their auction and extended sessions; other
    exchanges get a plain 09:00-17:30 day, which is close enough for a fallback."""
    minutes = now_market.hour * 60 + now_market.minute
    tz_name = market_timezone_name(symbol)
    if tz_name == 'Europe/London':
        calendar = session_calendar("uk_equity_sessions.json")
        day = now_market.date().isoformat()
        if now_market.weekday() >= 5 or day in calendar.get("holidays", ()):
            return "CLOSED"
        close = 12 * 60 + 30 if day in calendar.get("earlyCloses", ()) else 16 * 60 + 30
        if 7 * 60 <= minutes < 8 * 60:
            return "PRE"
        if 8 * 60 <= minutes < close:
            return "REGULAR"
        if close <= minutes < close + 60:
            return "POST"
        return "CLOSED"
    if tz_name == 'America/New_York':
        is_equity = us_equity_symbol(symbol)
        if is_equity and us_trading_day(now_market.date()) is False:
            return "CLOSED"
        early = is_equity and now_market.date().isoformat() in us_session_calendar().get("earlyCloses", ())
        close = 13 * 60 if early else 16 * 60
        late_close = 17 * 60 if early else 20 * 60
        if 4 * 60 <= minutes < 9 * 60 + 30:
            return "PRE"
        if 9 * 60 + 30 <= minutes < close:
            return "REGULAR"
        if close <= minutes < late_close:
            return "POST"
        return "CLOSED"
    return "REGULAR" if 9 * 60 <= minutes < 17 * 60 + 30 else "CLOSED"

def valid_post_observation(symbol, timestamp, regular_time, receipt):
    stamp = finite_positive_number(timestamp)
    regular = finite_positive_number(regular_time)
    if stamp is None or stamp > receipt.timestamp() or (regular and stamp <= regular):
        return False
    if receipt.weekday() >= 5 or clock_market_state(symbol, receipt) != "POST":
        return False
    if market_timezone_name(symbol) == "America/New_York" and us_trading_day(receipt.date()) is not True:
        return False
    try:
        observed = datetime.fromtimestamp(stamp, receipt.tzinfo)
    except (OSError, OverflowError, ValueError):
        return False
    return observed.date() == receipt.date() and clock_market_state(symbol, observed) == "POST"


def premarket_observation_time(timestamp, symbol, now_market):
    """Return a bar time only when it belongs to today's exchange pre-market."""
    stamp = finite_positive_number(timestamp)
    zone = market_timezone(symbol)
    if stamp is None or zone is None:
        return None
    try:
        observed = datetime.fromtimestamp(stamp, zone)
        current = now_market.astimezone(zone)
    except (OSError, OverflowError, TypeError, ValueError):
        return None
    if observed.date() != current.date() or observed > current:
        return None

    minutes = observed.hour * 60 + observed.minute
    timezone_name = market_timezone_name(symbol)
    if timezone_name == "America/New_York":
        in_session = 4 * 60 <= minutes < 9 * 60 + 30
    elif timezone_name == "Europe/London":
        in_session = 7 * 60 <= minutes < 8 * 60
    else:
        in_session = False
    return int(stamp) if in_session else None

def market_date_for_symbol(symbol):
    tz = market_timezone(symbol)
    now = datetime.now(tz) if tz is not None else datetime.now(timezone.utc)
    return now.date().isoformat()

def get_cached_prev_close(symbol):
    with cache_lock():
        current_cache = load_cache_unlocked()
        prev_cache = current_cache.get(PREV_CLOSE_CACHE_KEY, {})
    entry = prev_cache.get(symbol)
    if not isinstance(entry, dict):
        return None
    listing = resolve_symbol_alias(symbol)
    if entry.get('providerSymbol', symbol) != listing or entry.get('date') != market_date_for_symbol(listing):
        return None
    ts = entry.get('timestamp')
    if ts and (time.time() - ts > PREV_CLOSE_CACHE_MAX_AGE_SECONDS):
        return None
    value = entry.get('value')
    try:
        value = float(value)
    except Exception:
        return None
    if not math.isfinite(value) or value <= 0:
        return None
    return value

def set_cached_prev_close(symbol, value):
    with cache_lock():
        current_cache = load_cache_unlocked()
        prev_cache = current_cache.get(PREV_CLOSE_CACHE_KEY)
        if not isinstance(prev_cache, dict):
            prev_cache = {}
            current_cache[PREV_CLOSE_CACHE_KEY] = prev_cache
        listing = resolve_symbol_alias(symbol)
        prev_cache[symbol] = {
            'providerSymbol': listing,
            'date': market_date_for_symbol(listing),
            'timestamp': time.time(),
            'value': value
        }
        save_cache_unlocked(current_cache)

def make_request(url, params=None, headers=None):
    """Generic request helper handling requests/urllib differences"""
    if params is None:
        params = {}
    
    if REQUESTS_AVAILABLE and requests is not None:
        try:
            response = requests.get(url, params=params, headers=headers, timeout=15)
            response.raise_for_status()
            try:
                return response.json()
            except ValueError:
                return response.text # Return text if JSON decode fails (e.g. CSV)
        except requests.exceptions.HTTPError as e:
            raise e
        except requests.exceptions.RequestException as e:
            log_error(f"Request failed via requests: {e}")
            return None
    else:
        try:
            if params:
                query = urllib.parse.urlencode(params)
                full_url = f"{url}?{query}"
            else:
                full_url = url
                
            req = urllib.request.Request(full_url, headers=headers or {})
            with urllib.request.urlopen(req, timeout=15) as resp:
                status = getattr(resp, "status", 200)
                if status >= 400:
                    raise urllib.error.HTTPError(full_url, status, "HTTP Error", resp.headers, None)
                data = resp.read().decode('utf-8')
                try:
                    return json.loads(data)
                except json.JSONDecodeError:
                    return data
        except urllib.error.HTTPError as e:
            raise e
        except urllib.error.URLError as e:
            log_error(f"Request failed via urllib: {e}")
            return None
        except Exception as e:
            log_error(f"Unexpected error during urllib request: {e}")
            return None

def make_fmp_request(url, params=None):
    if not FMP_API_KEY:
        # Don't raise exception here, let the fetcher handle missing key
        return None
    if params is None:
        params = {}
    params['apikey'] = FMP_API_KEY
    return make_request(url, params)

UK_SUFFIXES = ('.L', '.LON', '.XC')

def is_uk_symbol(symbol):
    return symbol.upper().endswith(UK_SUFFIXES)

def resolve_symbol_alias(symbol):
    return resolve_provider_symbol(symbol, SYMBOL_ALIASES)

def history_symbol_for_prev_close(symbol):
    """Map alt-venue UK symbols to a primary history symbol."""
    return history_symbol_for_resolved_symbol(resolve_symbol_alias(symbol))

def history_symbol_for_resolved_symbol(upper):
    """Map an already-resolved provider symbol to the primary UK listing."""
    if upper.endswith('.XC'):
        return upper.replace('.XC', '.L')
    return upper

# Only a trailing London suffix is a suffix; a plain replace() would also rewrite
# ".L" inside tickers such as "ABC.LON" or "A.LSE.L".
LSE_SUFFIX_PATTERN = re.compile(r'\.(?:LON|L)$')

def handle_lse_symbol(symbol):
    """Convert London Stock Exchange symbols for FMP API (alias-resolved)."""
    upper = resolve_symbol_alias(symbol)
    return LSE_SUFFIX_PATTERN.sub('.L', upper)

def resolve_market_state(reported_state, clock_state, now_market):
    """Pick the market state: Yahoo's own marketState when present (it knows
    holidays and early closes), otherwise the clock-derived state, forced to
    CLOSED on weekends. The clock also covers known US and UK holidays."""
    if isinstance(reported_state, str):
        normalized = reported_state.strip().upper()
        if normalized in ("REGULAR", "PRE", "POST"):
            return normalized
        if normalized in ("CLOSED", "PREPRE", "POSTPOST"):
            return "CLOSED"
    if now_market.weekday() >= 5:
        return "CLOSED"
    return clock_state

def trading_currency(ticker, info):
    """The currency prices are quoted in. `financialCurrency` is the currency
    of the company's accounts (USD for a London-listed miner, say), so it is
    not a substitute; the chart metadata is."""
    # A dict in yfinance 1.8; any read-only mapping it may become reads the same way.
    currency = info.get('currency') if isinstance(info, collections.abc.Mapping) else None
    if currency:
        return currency
    try:
        metadata = ticker.history_metadata
        # A dict in older yfinance, a read-only HistoryMetadata mapping in 1.8.
        if isinstance(metadata, collections.abc.Mapping):
            return metadata.get('currency')
    except Exception:
        pass
    return None

def normalize_currency(raw_currency, symbol, resolved_symbol=None):
    """Normalize currency codes and detect pence-based quotes."""
    raw = "" if raw_currency is None else str(raw_currency).strip()
    if not raw:
        provider_symbol = resolved_symbol if resolved_symbol is not None else resolve_symbol_alias(symbol)
        if is_uk_symbol(provider_symbol):
            uses_pence = provider_symbol.endswith(('.L', '.LON'))
            return "GBP", uses_pence
        return None, False

    if raw in ("GBp", "GBX"):
        return "GBP", True

    return raw.upper(), False

# --- Twelve Data Fetcher ---

def handle_twelvedata_symbol(symbol):
    """Convert symbols for Twelve Data (e.g. AV.L -> AV, exchange=LSE)"""
    # Twelve Data usually takes symbol and exchange separately or handles suffix
    # For LSE, it often uses just the ticker if exchange is specified, or ticker.L
    # We'll try to map common suffixes to exchanges if needed, or just pass through
    return handle_twelvedata_resolved_symbol(resolve_symbol_alias(symbol))

def handle_twelvedata_resolved_symbol(upper):
    """Format a provider symbol that has already passed through alias resolution."""
    if upper == '^FTSE':
        return 'FTSE', None
    if upper.endswith('.XC'):
        upper = upper[:-len('.XC')] + '.L'
    if LSE_SUFFIX_PATTERN.search(upper):
        # Strip suffix, specify exchange in params
        return LSE_SUFFIX_PATTERN.sub('', upper), "LSE"
    return upper, None

PROVIDER_COOLDOWN_KEY = "_provider_cooldown"
TWELVE_DATA_COOLDOWN_SECONDS = 65

def provider_cooldown_remaining(provider, now=None):
    now = time.time() if now is None else now
    with cache_lock():
        cooldowns = load_cache_unlocked().get(PROVIDER_COOLDOWN_KEY)
    until = cooldowns.get(provider) if isinstance(cooldowns, dict) else None
    return max(0.0, until - now) if isinstance(until, (int, float)) else 0.0

def start_provider_cooldown(provider, seconds, now=None):
    now = time.time() if now is None else now
    with cache_lock():
        current_cache = load_cache_unlocked()
        cooldowns = current_cache.get(PROVIDER_COOLDOWN_KEY)
        if not isinstance(cooldowns, dict):
            cooldowns = {}
            current_cache[PROVIDER_COOLDOWN_KEY] = cooldowns
        cooldowns[provider] = now + seconds
        save_cache_unlocked(current_cache)

def twelvedata_request(url, params):
    """A Twelve Data request that stands down for a minute after the service
    says the per-minute allowance is used up, instead of spending the rest of
    the batch on requests that will also be refused. The pause is kept in the
    cache file because each batch may run in a new process."""
    if provider_cooldown_remaining("twelvedata") > 0:
        return None
    try:
        data = make_request(url, params)
    except Exception as e:
        if getattr(e, 'code', None) == 429 or getattr(getattr(e, 'response', None), 'status_code', None) == 429:
            start_provider_cooldown("twelvedata", TWELVE_DATA_COOLDOWN_SECONDS)
            print("Twelve Data allowance used up; pausing it for a minute", file=sys.stderr)
            return None
        raise
    if isinstance(data, dict) and data.get('code') == 429:
        start_provider_cooldown("twelvedata", TWELVE_DATA_COOLDOWN_SECONDS)
        print("Twelve Data allowance used up; pausing it for a minute", file=sys.stderr)
        return None
    return data

def fetch_historical_data_twelvedata(symbol, start_date, end_date):
    """Fetch historical data from Twelve Data"""
    if not TWELVE_DATA_API_KEY:
        print(f"Twelve Data API key missing for {symbol}", file=sys.stderr)
        return None

    ticker, exchange = handle_twelvedata_resolved_symbol(symbol)
    
    url = f"{TWELVE_DATA_BASE_URL}/time_series"
    params = {
        'symbol': ticker,
        'interval': '1day',
        'start_date': start_date,
        'end_date': end_date,
        'apikey': TWELVE_DATA_API_KEY,
        'order': 'ASC'
    }
    if exchange:
        params['exchange'] = exchange
        
    print(f"Fetching historical data for {symbol} using Twelve Data", file=sys.stderr)
    
    try:
        data = twelvedata_request(url, params)
        
        if not data:
            return None
            
        if 'code' in data and data['code'] != 200:
            print(f"Twelve Data error: {data.get('message')}", file=sys.stderr)
            return None
            
        if 'status' in data and data['status'] == 'error':
             print(f"Twelve Data error: {data.get('message')}", file=sys.stderr)
             return None

        if 'values' not in data:
            print(f"No values in Twelve Data response for {symbol}", file=sys.stderr)
            return None
            
        meta = data.get("meta")
        currency = meta.get("currency") if isinstance(meta, dict) else None
        _, uses_pence = normalize_currency(currency, symbol, resolved_symbol=symbol)
        historical_data = []
        for entry in data['values']:
            # entry format: {'datetime': '2023-10-27', 'open': '10.50', ...}
            try:
                date_obj = datetime.strptime(entry['datetime'], '%Y-%m-%d')
                timestamp = int(date_obj.timestamp())
                
                close_price = float(entry['close'])
                if uses_pence:
                    close_price /= 100.0
                historical_data.append({
                    'timestamp': timestamp,
                    'symbol': symbol,
                    'price': close_price,
                    'previousClose': 0.0 # Placeholder, will fix in post-processing if possible
                })
            except Exception as e:
                log_error(f"Error parsing Twelve Data entry: {e}")
                continue
        
        # Fix previousClose
        for i in range(len(historical_data)):
            if i > 0:
                historical_data[i]['previousClose'] = historical_data[i-1]['price']
            else:
                # First entry, use open from the API response if we can find it matching this timestamp
                # Or just use current price as fallback
                historical_data[i]['previousClose'] = historical_data[i]['price']

        print(f"Twelve Data retrieved {len(historical_data)} data points for {symbol}", file=sys.stderr)
        return historical_data

    except Exception as e:
        log_error(f"Twelve Data fetch failed for {symbol}: {e}")
        return None


def previous_close_index(count, session_started_today, showing_pre_market):
    """Index of the finished session whose close a quote's day change is measured against."""
    if count == 0:
        return None
    if not session_started_today and not showing_pre_market and count > 1:
        return count - 2
    return count - 1


def previous_close_for_quote(completed_closes, session_started_today, showing_pre_market, fallback=None):
    """Pick the close a quote's day change is measured against.

    `completed_closes` are the closes of finished sessions, oldest first.
    """
    index = previous_close_index(len(completed_closes), session_started_today, showing_pre_market)
    return fallback if index is None else completed_closes[index]

def latest_intraday_observation(ticker):
    """Keep the close and the timestamp from the same bar."""
    history = ticker.history(period="2d", interval="5m", prepost=True, auto_adjust=False)
    if history.empty:
        return None, None
    price = finite_positive_number(history.iloc[-1]["Close"])
    try:
        observed = finite_positive_number(history.index[-1].timestamp())
    except (AttributeError, OSError, OverflowError, TypeError, ValueError):
        observed = None
    return price, int(observed) if observed is not None else None


def fetch_real_time_quote_yfinance(symbol):
    """Fetch real-time quote using yfinance with pre-market data and fallbacks."""
    if not YFINANCE_AVAILABLE:
        return None
        
    try:
        resolved_symbol = resolve_symbol_alias(symbol)
        ticker = yf.Ticker(resolved_symbol)
        history_symbol = history_symbol_for_resolved_symbol(resolved_symbol)
        history_ticker = yf.Ticker(history_symbol) if history_symbol != resolved_symbol else ticker
        
        # 1. Get daily history to find a reliable previous day's close.
        # Fetch more days to ensure we get complete trading day data
        daily_hist = history_ticker.history(period="5d", interval="1d", auto_adjust=False)
        if daily_hist.empty:
            return None
        
        # Sort by date to ensure we get the most recent complete day
        daily_hist = daily_hist.sort_index()
        
        # Remove today's data if it's incomplete (during market hours)
        today = exchange_today(daily_hist.index, resolved_symbol)
        complete_days = daily_hist[daily_hist.index.to_series().dt.date < today]
        
        bar_dates = complete_days.index.to_series().dt.date.tolist()
        completed = [
            (day, close)
            for day, close in zip(bar_dates, (finite_positive_number(raw) for raw in complete_days['Close'].tolist()))
            if close is not None
        ]
        completed_closes = [close for _, close in completed]
        # The exchange-local date of the bar used as the previous close, so the
        # app can tell which session it closed. None when not known.
        previous_close_date = None
        session_started_today = len(complete_days) < len(daily_hist)
        if completed_closes:
            previous_close = completed_closes[-1]
            previous_close_date = completed[-1][0]
        else:
            previous_close = finite_positive_number(daily_hist.iloc[-1]['Close'])
            if previous_close is None:
                return None

        regular_market_price = None  # Keep track of actual regular market price
        regular_market_time = None  # Timestamp from exchange
        info = {}
        pre_market_price = None
        post_market_price = None
        market_state = "REGULAR"
        reported_market_state = None
        
        currency = None

        # 2. Get comprehensive ticker info for pre/post market data
        try:
            info = ticker.info
            currency = trading_currency(ticker, info)
            reported_market_state = info.get('marketState')
            
            # Extract timestamp from regularMarketTime
            if 'regularMarketTime' in info and info['regularMarketTime'] is not None:
                regular_market_time = int(info['regularMarketTime'])
            
            # Extract pre-market data
            if 'preMarketPrice' in info and info['preMarketPrice'] is not None:
                pre_market_price = finite_positive_number(info['preMarketPrice'])
            
            # Extract post-market data
            if 'postMarketPrice' in info and info['postMarketPrice'] is not None:
                if not isinstance(info['postMarketPrice'], bool):
                    post_market_price = finite_positive_number(info['postMarketPrice'])
            
            # Get regular market price
            if 'regularMarketPrice' in info and info['regularMarketPrice'] is not None:
                regular_market_price = finite_positive_number(info['regularMarketPrice'])
                
        except Exception as e:
            log_error(f"yfinance info fetch failed for {symbol}: {e}. Falling back to other methods.")
            # The chart metadata still names the quote currency, so a pound-quoted
            # London listing is not mistaken for a pence one by the suffix rule.
            if currency is None:
                currency = trading_currency(ticker, {})

        # 3. Try to get the latest price using fast_info if we don't have it yet
        market_tz = market_timezone(resolved_symbol)
        now_market = datetime.now(market_tz) if market_tz is not None else datetime.now(timezone.utc)
        clock_state = clock_market_state(resolved_symbol, now_market)
        market_state = resolve_market_state(reported_market_state, clock_state, now_market)
        raw_pre_market_time = info.get("preMarketTime")
        source_pre_market_time = finite_positive_number(raw_pre_market_time)
        verified_pre_market_time = premarket_observation_time(
            raw_pre_market_time, resolved_symbol, now_market
        ) if raw_pre_market_time is not None else None
        pre_market_time = verified_pre_market_time
        post_market_time = finite_positive_number(info.get("postMarketTime"))
        if market_state == "POST" and post_market_price is not None and market_tz is not None and valid_post_observation(
            resolved_symbol, post_market_time, regular_market_time, now_market
        ):
            post_market_time = int(post_market_time)
        else:
            post_market_price = post_market_time = None
            if market_state == "POST" and clock_state != "POST":
                market_state = clock_state
        valid_pre_market_session = market_state == "PRE" and clock_state == "PRE"
        if not valid_pre_market_session or verified_pre_market_time is None:
            pre_market_price = None
            pre_market_time = source_pre_market_time

        overnight_day = overnight_trade_date(now_market, "us-0400") if (
            market_tz is not None and us_equity_symbol(resolved_symbol)
            and info.get("exchangeTimezoneName", "America/New_York") == "America/New_York"
            and info.get("quoteType", "EQUITY") in ("EQUITY", "ETF")
        ) else None
        if overnight_day:
            # Some feeds can already have a partial daily bar for Monday.
            # Neither that bar nor a generic last_price is Friday's official close.
            regular_day = prior_us_session(overnight_day)
            if regular_market_time and not regular_observation_on(regular_market_time, regular_day, market_tz):
                regular_market_price = None
            if regular_market_price is None:
                regular_market_time = None
                regular_market_price = daily_close_on(daily_hist, regular_day)
            baseline_day = prior_us_session(regular_day) if regular_day else None
            ordinary_baseline = daily_close_on(daily_hist, baseline_day)
            previous_close = ordinary_baseline or finite_positive_number(info.get("regularMarketPreviousClose"))
            previous_close_date = baseline_day if ordinary_baseline else None
            if regular_market_price is None or previous_close is None:
                return None
        if regular_market_price is None and not valid_pre_market_session:
            regular_market_time = None
            try:
                regular_market_price = finite_positive_number(ticker.fast_info['last_price'])
                if currency is None:
                    currency = ticker.fast_info.get('currency')
            except Exception as e:
                log_error(f"yfinance fast_info failed for {symbol}: {e}. Falling back to intraday history.")

        intraday_market_time = None
        if valid_pre_market_session:
            # An optional pre-market lookup must never replace a regular quote
            # with an old/untimed bar, or discard it if the history call fails.
            if pre_market_price is None:
                try:
                    price, observed = latest_intraday_observation(ticker)
                    observed = premarket_observation_time(observed, resolved_symbol, now_market)
                    if price is not None and observed is not None:
                        pre_market_price, pre_market_time = price, observed
                except Exception:
                    log_error(f"Pre-market history unavailable for {symbol}; using the regular price.")
            if regular_market_price is None:
                regular_market_time = None
        elif regular_market_price is None:
            regular_market_price, intraday_market_time = latest_intraday_observation(ticker)

        if regular_market_price is None:
            regular_market_price = previous_close
        current_price = regular_market_price
        showing_pre_market = valid_pre_market_session and pre_market_price is not None
        if showing_pre_market:
            current_price = pre_market_price
        elif market_state == "POST" and post_market_price is not None:
            current_price = post_market_price

        # With no bar for today (weekend, holiday, before the open) the regular price
        # is the last completed close, so the close to compare it with is the one
        # before. A pre-market price is still compared with the last completed close.
        if not overnight_day:
            index = previous_close_index(
                len(completed_closes),
                session_started_today,
                showing_pre_market=showing_pre_market,
            )
            if index is not None:
                previous_close, previous_close_date = completed_closes[index], completed[index][0]

        normalized_currency, uses_pence = normalize_currency(
            currency, resolved_symbol, resolved_symbol=resolved_symbol
        )
        if uses_pence:
            current_price /= 100.0
            previous_close /= 100.0
            if regular_market_price is not None:
                regular_market_price /= 100.0
            if pre_market_price is not None:
                pre_market_price /= 100.0
            if post_market_price is not None:
                post_market_price /= 100.0
            
        # Keep the timestamp attached to the selected extended-hours quote/bar.
        if showing_pre_market:
            timestamp = int(pre_market_time)
        elif market_state == "POST" and post_market_price is not None:
            timestamp = post_market_time
        else:
            timestamp = regular_market_time if regular_market_time is not None else (
                intraday_market_time if intraday_market_time is not None else int(time.time())
            )

        overnight = yahoo_overnight(resolved_symbol, info, daily_hist, now_market) if overnight_day else None
        if overnight_day:
            # Ignore Friday's retained PRE/POST fields. The display quote is
            # independent of regularMarketPrice and the ordinary day baseline.
            observed = overnight["quote"] if overnight else None
            if observed and uses_pence:
                observed["price"] /= 100.0
            market_state = "OVERNIGHT" if observed else "CLOSED"
            current_price = observed["price"] if observed else regular_market_price
        return {
            'symbol': symbol,
            'price': current_price,  
            'regularMarketPrice': regular_market_price,
            'previousClose': previous_close,
            'previousCloseDate': previous_close_date.isoformat() if previous_close_date else None,
            'preMarketPrice': pre_market_price,
            'postMarketPrice': post_market_price,
            'regularMarketTime': regular_market_time,
            'overnight': overnight,
            'preMarketTime': pre_market_time,
            'postMarketTime': post_market_time,
            'marketState': market_state,
            'timestamp': timestamp,
            'currency': normalized_currency
        }
        
    except Exception as e:
        log_error(f"yfinance fetch failed for {symbol}: {e}")
        return None


def fetch_real_time_quote_fmp(symbol):
    """Fetch real-time quote from FMP API (fallback)"""
    resolved_symbol = resolve_symbol_alias(symbol)
    api_symbol = LSE_SUFFIX_PATTERN.sub('.L', resolved_symbol)
    url = f"{FMP_BASE_URL}/quote/{api_symbol}"
    try:
        data = make_fmp_request(url)
        
        if not data or len(data) == 0:
            return None
            
        quote = data[0]
        if not usable_generic_quote_time(resolved_symbol, quote.get('timestamp')):
            return None
        
        current_price = quote.get('price', 0)
        previous_close = quote.get('previousClose', 0)
        timestamp = quote.get('timestamp', int(time.time()))
        raw_currency = quote.get('currency')
        
        if current_price <= 0 or previous_close <= 0:
            return None
        
        normalized_currency, uses_pence = normalize_currency(
            raw_currency, symbol, resolved_symbol=resolved_symbol
        )
        if uses_pence:
            current_price = current_price / 100.0
            previous_close = previous_close / 100.0
            
        return {
            'symbol': symbol,
            'price': current_price,
            'previousClose': previous_close,
            'timestamp': timestamp,
            'regularMarketTime': quote.get('timestamp'),
            'currency': normalized_currency
        }
    except Exception as e:
        # Re-raise HTTP errors
        if "HTTP Error" in str(e) or hasattr(e, 'code') or (hasattr(e, 'response') and hasattr(e.response, 'status_code')):
            raise e
        log_error(f"FMP fetch failed for {symbol}: {e}")
        return None

def fetch_real_time_quote_twelvedata(symbol):
    """Fetch real-time quote from Twelve Data (fallback)."""
    if not TWELVE_DATA_API_KEY:
        return None

    resolved_symbol = resolve_symbol_alias(symbol)
    base_symbol, exchange = handle_twelvedata_resolved_symbol(resolved_symbol)
    url = f"{TWELVE_DATA_BASE_URL}/quote"
    params = {
        'symbol': base_symbol,
        'apikey': TWELVE_DATA_API_KEY
    }
    if exchange:
        params['exchange'] = exchange

    try:
        data = twelvedata_request(url, params)
        if not data:
            return None

        if data.get('status') == 'error' or data.get('code') not in (None, 200):
            print(f"Twelve Data error for {symbol}: {data.get('message')}", file=sys.stderr)
            return None

        close_raw = data.get('close')
        previous_close_raw = data.get('previous_close')
        timestamp = data.get('timestamp')
        if not usable_generic_quote_time(resolved_symbol, timestamp):
            return None

        if close_raw is None or previous_close_raw is None:
            return None

        close_price = float(close_raw)
        previous_close = float(previous_close_raw)

        normalized_currency, uses_pence = normalize_currency(
            data.get('currency'), symbol, resolved_symbol=resolved_symbol
        )
        if uses_pence:
            close_price /= 100.0
            previous_close /= 100.0

        return {
            'symbol': symbol,
            'price': close_price,
            'regularMarketPrice': close_price,
            'previousClose': previous_close,
            'timestamp': int(timestamp) if timestamp is not None else int(time.time()),
            'regularMarketTime': timestamp,
            'currency': normalized_currency
        }
    except Exception as e:
        log_error(f"Twelve Data fetch failed for {symbol}: {e}")
        return None

def needs_prev_close_backfill(symbol, current_price, previous_close, currency):
    try:
        if previous_close is None or not math.isfinite(float(previous_close)) or float(previous_close) <= 0:
            return True
    except Exception:
        return True

    return False

def fetch_previous_close_twelvedata(symbol):
    if not TWELVE_DATA_API_KEY:
        return None

    history_symbol = history_symbol_for_prev_close(symbol)
    if history_symbol != symbol:
        print(f"Prev close: mapping {symbol} -> {history_symbol} for Twelve Data history", file=sys.stderr)
    ticker, exchange = handle_twelvedata_resolved_symbol(history_symbol)
    url = f"{TWELVE_DATA_BASE_URL}/time_series"
    params = {
        'symbol': ticker,
        'interval': '1day',
        'outputsize': 2,
        'order': 'ASC',
        'apikey': TWELVE_DATA_API_KEY
    }
    if exchange:
        params['exchange'] = exchange

    try:
        data = twelvedata_request(url, params)
        if not data or 'values' not in data:
            return None

        values = data.get('values') or []
        if not values:
            return None

        try:
            values = sorted(values, key=lambda v: v.get('datetime', ''))
        except Exception:
            pass

        target = values[-2] if len(values) > 1 else values[-1]
        prev_close_raw = target.get('close')
        if prev_close_raw is None:
            return None

        prev_close = float(prev_close_raw)
        currency = None
        meta = data.get('meta')
        if isinstance(meta, dict):
            currency = meta.get('currency')

        normalized_currency, uses_pence = normalize_currency(
            currency, symbol, resolved_symbol=history_symbol
        )
        if uses_pence:
            prev_close /= 100.0

        if not math.isfinite(prev_close) or prev_close <= 0:
            return None

        return prev_close
    except Exception as e:
        log_error(f"Twelve Data previous close fetch failed for {symbol}: {e}")
        return None

def fetch_previous_close_yfinance(symbol):
    if not YFINANCE_AVAILABLE:
        return None

    try:
        history_symbol = history_symbol_for_prev_close(symbol)
        if history_symbol != symbol:
            print(f"Prev close: mapping {symbol} -> {history_symbol} for yfinance history", file=sys.stderr)
        ticker = yf.Ticker(history_symbol)
        daily_hist = ticker.history(period="5d", interval="1d", auto_adjust=False)
        market_date = datetime.strptime(market_date_for_symbol(history_symbol), "%Y-%m-%d").date()
        previous_close = None

        if not daily_hist.empty:
            daily_hist = daily_hist.sort_index()
            complete_days = daily_hist[daily_hist.index.to_series().dt.date < market_date]
            for raw_close in reversed(complete_days['Close'].tolist()):
                previous_close = finite_positive_number(raw_close)
                if previous_close is not None:
                    break

        # Some index tickers intermittently expose a NaN/null daily close while
        # their intraday history remains intact. Use the last finite close from
        # the latest completed market session before giving up on the provider.
        if previous_close is None:
            hourly_hist = ticker.history(
                period="5d",
                interval="1h",
                prepost=False,
                auto_adjust=False
            )
            if not hourly_hist.empty:
                hourly_hist = hourly_hist.sort_index()
                completed_hours = hourly_hist[
                    hourly_hist.index.to_series().dt.date < market_date
                ]
                for raw_close in reversed(completed_hours['Close'].tolist()):
                    previous_close = finite_positive_number(raw_close)
                    if previous_close is not None:
                        print(
                            f"Prev close: using completed-session hourly fallback for {symbol}",
                            file=sys.stderr
                        )
                        break

        if previous_close is None:
            return None

        currency = None
        try:
            info = ticker.info
            currency = trading_currency(ticker, info)
        except Exception:
            # The chart metadata still names the quote currency when `info` fails.
            currency = trading_currency(ticker, {})

        normalized_currency, uses_pence = normalize_currency(
            currency, symbol, resolved_symbol=history_symbol
        )
        if uses_pence:
            previous_close /= 100.0

        return previous_close
    except Exception as e:
        log_error(f"yfinance previous close fetch failed for {symbol}: {e}")
        return None

def fetch_previous_close_from_history(symbol):
    prev_close = fetch_previous_close_twelvedata(symbol)
    if prev_close is not None:
        return prev_close

    prev_close = fetch_previous_close_yfinance(symbol)
    return prev_close

def apply_previous_close_backfill(symbol, quote):
    if not isinstance(quote, dict):
        return quote

    current_price = quote.get('regularMarketPrice') or quote.get('price')
    previous_close = quote.get('previousClose')
    currency = quote.get('currency')

    listing = resolve_symbol_alias(symbol)
    if not needs_prev_close_backfill(listing, current_price, previous_close, currency):
        return quote

    price_value = None
    try:
        price_value = float(current_price)
    except Exception:
        price_value = None

    epsilon = max(0.0001, (price_value or 0) * 0.0001)

    print(f"Prev close backfill needed for {symbol}. current={current_price} prev={previous_close} currency={currency}", file=sys.stderr)

    # The legacy .XC suffix normally resolves to .L. Keep its cross-venue
    # scale check, but never apply it to an alias for a non-UK instrument.
    alternative_uk = listing.endswith('.XC') or (symbol.upper().endswith('.XC') and is_uk_symbol(listing))
    cached_prev = get_cached_prev_close(symbol)
    if cached_prev is not None:
        if alternative_uk:
            print(f"Prev close cache bypassed for {symbol} to refetch history", file=sys.stderr)
            cached_prev = None
        elif price_value is not None and abs(cached_prev - price_value) <= epsilon and is_uk_symbol(listing):
            print(f"Prev close cache matches current price for {symbol}; refetching history", file=sys.stderr)
            cached_prev = None
        else:
            print(f"Prev close backfill using cached value for {symbol}: {cached_prev}", file=sys.stderr)
            quote['previousClose'] = cached_prev
            quote['previousCloseDate'] = None
            return quote

    fetched_prev = fetch_previous_close_from_history(symbol)
    if fetched_prev is None:
        print(f"Prev close backfill failed for {symbol}: no history result", file=sys.stderr)
        return quote

    if alternative_uk and price_value is not None:
        try:
            ratio = float(price_value) / float(fetched_prev)
        except Exception:
            ratio = None
        if ratio is not None:
            if ratio > 50 and ratio < 200:
                fetched_prev = float(fetched_prev) * 100.0
                print(f"Prev close scale adjust for {symbol}: matched current price scale (x100)", file=sys.stderr)
            elif ratio > 0 and ratio < 0.02:
                fetched_prev = float(fetched_prev) / 100.0
                print(f"Prev close scale adjust for {symbol}: matched current price scale (/100)", file=sys.stderr)

    try:
        prev_close_value = float(previous_close) if previous_close is not None else None
    except Exception:
        prev_close_value = None

    if prev_close_value is None or not math.isfinite(prev_close_value) or prev_close_value <= 0 or (price_value is not None and abs(fetched_prev - prev_close_value) > epsilon):
        quote['previousClose'] = fetched_prev
        quote['previousCloseDate'] = None  # The history fallback does not say which session it is.
        print(f"Prev close backfill applied for {symbol}: {fetched_prev}", file=sys.stderr)
    else:
        print(f"Prev close backfill skipped for {symbol}: history close ~= current prev close", file=sys.stderr)

    if price_value is None or abs(fetched_prev - price_value) > epsilon or not is_uk_symbol(listing):
        set_cached_prev_close(symbol, fetched_prev)
    return quote

def validated_provider_quote(symbol, provider, quote):
    # History can supply a missing close, but cannot repair a bad observation.
    # Skip that provider call entirely when this quote could never be used.
    if has_valid_observation(quote):
        quote = apply_previous_close_backfill(symbol, quote)
    if is_valid_quote(quote):
        print(f"Using {provider} for real-time data: {symbol}", file=sys.stderr)
        return quote
    if quote is not None:
        print(
            f"{provider} returned an incomplete quote for {symbol}; trying the next provider",
            file=sys.stderr
        )
    return None

def fetch_real_time_quote(symbol):
    """Fetch real-time quote using yfinance first, FMP as fallback"""
    # TODO: Make real-time priority configurable too? 
    # For now sticking to yfinance -> FMP as requested, only historical has deep problems
    if YFINANCE_AVAILABLE:
        result = fetch_real_time_quote_yfinance(symbol)
        result = validated_provider_quote(symbol, "yfinance", result)
        if result is not None:
            return result

    twelvedata_result = fetch_real_time_quote_twelvedata(symbol)
    twelvedata_result = validated_provider_quote(symbol, "Twelve Data", twelvedata_result)
    if twelvedata_result is not None:
        return twelvedata_result

    fmp_result = fetch_real_time_quote_fmp(symbol)
    return validated_provider_quote(symbol, "FMP", fmp_result)

def yfinance_reported_currency(ticker):
    """Currency reported by yfinance for a ticker (history metadata, then fast_info, then info)."""
    for getter in (
        lambda: ticker.history_metadata.get('currency'),
        lambda: ticker.fast_info['currency'],
        lambda: ticker.info.get('currency'),
    ):
        try:
            value = getter()
            if value:
                return value
        except Exception:
            continue
    return None

HOURLY_HISTORY_MAX_DAYS = 700

def fetch_historical_data_yfinance(symbol, start_date, end_date):
    """Fetch historical data using yfinance"""
    if not YFINANCE_AVAILABLE:
        return None
        
    max_retries = 2
    for attempt in range(max_retries):
        try:
            ticker = yf.Ticker(symbol)
            start_dt = datetime.strptime(start_date, '%Y-%m-%d')
            end_dt = datetime.strptime(end_date, '%Y-%m-%d')
            
            # Yahoo serves hourly bars for roughly the last two years only; an older
            # start date makes the whole request fail, so those ranges use daily bars.
            hourly_available = (datetime.now() - start_dt).days <= HOURLY_HISTORY_MAX_DAYS
            hist = ticker.history(
                start=start_dt,
                end=end_dt + timedelta(days=1),
                prepost=hourly_available,
                auto_adjust=False,
                interval="1h" if hourly_available else "1d"
            )
            
            if hist.empty:
                if attempt < max_retries - 1:
                    print(f"yfinance historical returned empty for {symbol}, retrying...", file=sys.stderr)
                    time.sleep(1)
                    continue
                return None
                
            historical_data = []
            prev_close_raw = None
            _, uses_pence = normalize_currency(
                yfinance_reported_currency(ticker), symbol, resolved_symbol=symbol
            )
            
            for date, row in hist.iterrows():
                close_price_raw = finite_positive_number(row['Close'])
                if close_price_raw is None:
                    continue

                if prev_close_raw is not None:
                    previous_close_raw = prev_close_raw
                else:
                    previous_close_raw = finite_positive_number(row['Open']) or close_price_raw

                if uses_pence:
                    close_price = close_price_raw / 100.0
                    previous_close = previous_close_raw / 100.0
                else:
                    close_price = close_price_raw
                    previous_close = previous_close_raw
                
                historical_data.append({
                    'timestamp': int(date.timestamp()),
                    'symbol': symbol,
                    'price': close_price,
                    'previousClose': previous_close
                })
                
                prev_close_raw = close_price_raw
            
            print(f"yfinance retrieved {len(historical_data)} historical data points for {symbol}", file=sys.stderr)
            return historical_data
            
        except Exception as e:
            log_error(f"yfinance historical fetch failed for {symbol} (attempt {attempt+1}): {e}")
            if attempt < max_retries - 1:
                time.sleep(1)
    
    return None

def fetch_historical_data_fmp(symbol, start_date, end_date):
    """Fetch historical daily data from FMP API for the specified date range"""
    api_symbol = LSE_SUFFIX_PATTERN.sub('.L', symbol.upper())
    url = f"{FMP_BASE_URL}/historical-price-full/{api_symbol}"
    params = {
        'from': start_date,
        'to': end_date
    }
    
    print(f"Fetching historical data for {api_symbol} from {start_date} to {end_date} using FMP", file=sys.stderr)
    data = make_fmp_request(url, params)
    
    if not data or 'historical' not in data:
        print(f"No historical data received for {api_symbol}", file=sys.stderr)
        return []
    
    historical_data = []
    reported_currency = data.get('currency')
    for entry in data['historical']:
        try:
            date_obj = datetime.strptime(entry['date'], '%Y-%m-%d')
            timestamp = int(date_obj.timestamp())
            
            close_price = entry['close']
            previous_close = entry.get('open', close_price)
            
            _, uses_pence = normalize_currency(
                entry.get('currency') or reported_currency, api_symbol, resolved_symbol=api_symbol
            )
            if uses_pence:
                close_price = close_price / 100.0
                previous_close = previous_close / 100.0
            
            historical_data.append({
                'timestamp': timestamp,
                'symbol': symbol,
                'price': close_price,
                'previousClose': previous_close
            })
        except Exception as e:
            log_error(f"Error processing historical entry for {api_symbol}: {e}")
            continue
    
    historical_data.sort(key=lambda x: x['timestamp'])
    print(f"FMP retrieved {len(historical_data)} historical data points for {api_symbol}", file=sys.stderr)
    return historical_data

def get_fetch_priority(symbol):
    """Return the configured provider order for historical data.

    DATA_SOURCE_PRIORITY may be a list or a JSON-encoded list; a plain string is
    treated as a single provider. The user's order is respected for all symbols
    (including LSE listings, where a paid FMP plan may be available).
    """
    default_priority = ["yfinance", "fmp"]
    config_priority = CONFIG.get("DATA_SOURCE_PRIORITY")

    if isinstance(config_priority, str):
        try:
            config_priority = json.loads(config_priority)
        except (TypeError, ValueError):
            config_priority = [config_priority]

    return config_priority if isinstance(config_priority, list) else default_priority

def fetch_historical_data(symbol, start_date, end_date):
    """Fetch historical data using configured priority sources"""
    fetch_symbol = resolve_symbol_alias(symbol)
    if fetch_symbol != symbol:
        print(f"Historical alias: {symbol} -> {fetch_symbol}", file=sys.stderr)

    priority = get_fetch_priority(fetch_symbol)
    
    # Ensure we always have valid sources in the list
    # Filter duplicates and ensure valid names
    valid_sources = []
    seen = set()
    
    # Add user configured sources first
    for source in priority:
        s = source.lower()
        if s not in seen:
            valid_sources.append(s)
            seen.add(s)
    
    # Append default sources if not present (fallbacks)
    for source in ["yfinance", "fmp", "twelvedata"]:
        if source not in seen:
            valid_sources.append(source)
            seen.add(source)
            
    if fetch_symbol == symbol:
        print(f"Fetch priority for {symbol}: {valid_sources}", file=sys.stderr)
    else:
        print(f"Fetch priority for {fetch_symbol} (requested {symbol}): {valid_sources}", file=sys.stderr)
    
    last_error = None
    
    for source in valid_sources:
        try:
            result = None
            if source == "yfinance":
                if YFINANCE_AVAILABLE:
                    result = fetch_historical_data_yfinance(fetch_symbol, start_date, end_date)
                else:
                    print("Skipping yfinance (not available)", file=sys.stderr)
            elif source == "fmp":
                # For LSE, only try FMP if it's high priority or others failed
                result = fetch_historical_data_fmp(fetch_symbol, start_date, end_date)
            elif source == "twelvedata":
                result = fetch_historical_data_twelvedata(fetch_symbol, start_date, end_date)
            else:
                # Unknown or retired provider names (for example "stooq") are skipped.
                continue


            if result:
                if fetch_symbol != symbol:
                    for entry in result:
                        entry['symbol'] = symbol
                print(f"Successfully fetched historical data from {source} for {symbol}", file=sys.stderr)
                return result
                
        except Exception as e:
            log_error(f"Source {source} failed for {symbol}: {e}")
            
            # Check for specific errors to handle gracefully
            is_403 = False
            is_rate_limit = False
            
            if "HTTP Error 403" in str(e) or (hasattr(e, 'code') and e.code == 403):
                is_403 = True
            if "HTTP Error 429" in str(e) or (hasattr(e, 'code') and e.code == 429):
                is_rate_limit = True
                
            if is_403 and source == "fmp":
                print(f"FMP 403 Forbidden (Plan Restriction) for {symbol}. Skipping.", file=sys.stderr)
            
            last_error = e
            continue
            
    # If we get here, all sources failed
    if last_error:
        # Propagate the last error if it was an HTTP error, so main can handle codes
        # But since we might have tried multiple sources, maybe just throw NO_DATA
        # unless we want to report the specific error.
        # If FMP 403 was the last one, it might be misleading if others failed for other reasons.
        # Let's re-raise if it's a critical one or just return None to let main handle NO_DATA
        pass
        
    return None

SYMBOL_DEADLINE_SECONDS = 20.0
REQUEST_SPACING_SECONDS = 1.0

def fetch_quote_with_deadline(symbol, deadline_seconds):
    """Fetch one quote on a worker thread and give up waiting after `deadline_seconds`.

    A provider call that hangs must cost only its own symbol, not the whole batch.
    The abandoned thread is a daemon: it ends with its own request timeout, and its
    late result is discarded.
    """
    outcome = {}

    def work():
        FAILURE_CONTEXT.symbol = symbol
        try:
            outcome['quote'] = fetch_real_time_quote(symbol)
        except Exception as e:
            log_error(f"Error fetching {symbol}: {e}")
        finally:
            FAILURE_CONTEXT.symbol = None

    thread = threading.Thread(target=work, name=f"quote-{symbol}", daemon=True)
    thread.start()
    thread.join(max(0.0, deadline_seconds))
    if thread.is_alive():
        FAILURE_CAUSES[symbol] = "TIMEOUT"
        print(f"Quote for {symbol} exceeded {deadline_seconds:.0f}s; skipping it", file=sys.stderr)
        return None
    return outcome.get('quote')

def fetch_batch(symbols, time_budget_seconds=None):
    """Fetch quotes one symbol at a time, each with its own deadline.

    `time_budget_seconds` bounds the whole batch: symbols that cannot start within
    it are reported as timed out, so the caller still receives every other result.
    The caller checks the cache first and stores what this returns.
    """
    results = {}
    batch_deadline = (time.monotonic() + time_budget_seconds) if time_budget_seconds else None
    fetched_any = False

    for symbol in symbols:
        remaining = None if batch_deadline is None else batch_deadline - time.monotonic()
        if remaining is not None and remaining <= 1.0:
            FAILURE_CAUSES[symbol] = "TIMEOUT"
            results[symbol] = None
            continue

        # Space out provider requests, but never wait after the last one.
        if fetched_any:
            time.sleep(REQUEST_SPACING_SECONDS)
        fetched_any = True

        deadline = SYMBOL_DEADLINE_SECONDS if remaining is None else min(SYMBOL_DEADLINE_SECONDS, remaining)
        quote_data = fetch_quote_with_deadline(symbol, deadline)
        if is_valid_quote(quote_data):
            results[symbol] = quote_data
        else:
            print(f"Failed to fetch data for {symbol}", file=sys.stderr)
            results[symbol] = None

    return results

def make_json_safe(value):
    """Recursively replace non-finite floats so emitted JSON is standards compliant."""
    if isinstance(value, float):
        return value if math.isfinite(value) else None
    if isinstance(value, dict):
        return {key: make_json_safe(item) for key, item in value.items()}
    if isinstance(value, (list, tuple)):
        return [make_json_safe(item) for item in value]
    return value

def print_json(value):
    print(json.dumps(make_json_safe(value), allow_nan=False))

def fetch_single(symbol):
    """Fallback to single fetch logic"""
    try:
        quote_data = fetch_real_time_quote(symbol)
        if quote_data:
            timestamp_str = datetime.fromtimestamp(quote_data['timestamp']).strftime('%Y-%m-%d %H:%M:%S%z')
            close_price = quote_data['price']
            prev_close = quote_data['previousClose']
            
            return (timestamp_str, close_price, close_price, close_price, prev_close)
    except Exception as e:
        log_error(f"Single fetch failed for {symbol}: {e}")
    return None

def output_error(error_code, message, symbol=None, retry_after=None):
    """Output a structured JSON error"""
    error_obj = {
        'error': True,
        'error_code': error_code,
        'message': sanitize_log_message(message),
        'timestamp': int(time.time())
    }
    if symbol:
        error_obj['symbol'] = symbol
    if retry_after:
        error_obj['retry_after'] = retry_after

    print_json(error_obj)

def main():
    parser = argparse.ArgumentParser(description='Fetch stock data using multiple providers')
    parser.add_argument('--historical', action='store_true', help='Fetch historical price data')
    parser.add_argument('--json', action='store_true', help='Emit the unified per-symbol JSON response')
    parser.add_argument('symbols', nargs='*', help='Stock symbols to fetch')
    parser.add_argument('--start-date', help='Start date for historical data (YYYY-MM-DD)')
    parser.add_argument('--end-date', help='End date for historical data (YYYY-MM-DD)')
    parser.add_argument('--test-key', help='Test API key for a specific service (fmp, twelvedata)')
    parser.add_argument('--deadline-seconds', type=float, default=None,
                        help='Time budget for a quote batch; symbols not reached in time report TIMEOUT')

    args = parser.parse_args()

    if args.test_key:
        service = args.test_key.lower()
        result = False
        message = ""
        
        try:
            if service == 'fmp':
                # Try fetching a simple quote for AAPL using FMP
                data = fetch_real_time_quote_fmp("AAPL")
                if data and data.get('price', 0) > 0:
                    result = True
                    message = "Successfully verified FMP API key."
                else:
                    message = "Failed to verify FMP API key. Check validity (free plan covers US stocks)."
            elif service == 'twelvedata':
                # Try fetching time series for AAPL
                today = datetime.now().strftime('%Y-%m-%d')
                yesterday = (datetime.now() - timedelta(days=5)).strftime('%Y-%m-%d')
                data = fetch_historical_data_twelvedata("AAPL", yesterday, today)
                if data:
                    result = True
                    message = "Successfully verified Twelve Data API key."
                else:
                    message = "Failed to verify Twelve Data API key."
            else:
                message = f"Unknown service: {service}"
                
            print_json({
                'success': result,
                'message': message
            })
            
        except Exception as e:
            print_json({
                'success': False,
                'message': f"Exception during verification: {str(e)}"
            })
        sys.exit(0)

    if args.historical:
        if not args.symbols or not args.start_date or not args.end_date:
            print("Error: Historical mode requires symbol, start-date, and end-date", file=sys.stderr)
            output_error('INVALID_REQUEST', 'Historical mode requires symbol, start-date, and end-date')
            sys.exit(1)

        symbol = args.symbols[0]

        try:
            historical_data = fetch_historical_data(symbol, args.start_date, args.end_date)
            if historical_data:
                print_json(historical_data)
            else:
                output_error('NO_DATA', f'No historical data available for {symbol}', symbol=symbol)
        
        except Exception as e:
            # Generic error handling
            error_str = str(e)
            if 'timeout' in error_str.lower():
                output_error('TIMEOUT', f'Request timed out for {symbol}', symbol=symbol)
            elif 'rate limit' in error_str.lower():
                output_error('RATE_LIMIT', 'API rate limit exceeded.', symbol=symbol, retry_after=60)
            elif '403' in error_str:
                 output_error('API_KEY_RESTRICTED', 'Access forbidden (403). Check plan permissions.', symbol=symbol)
            else:
                output_error('NETWORK_ERROR', f'Error: {str(e)}', symbol=symbol)
            sys.exit(1)
            
    else:
        # Real-time data mode
        if len(args.symbols) < 1:
            print("Usage: python get_stock_data.py <TICKER_SYMBOL> [<TICKER_SYMBOL> ...]", file=sys.stderr)
            output_error('INVALID_REQUEST', 'No ticker symbol provided')
            sys.exit(1)

        symbols = [s.upper() for s in args.symbols]
        results, unusable = get_cached_quotes(symbols)
        symbols_to_fetch = [symbol for symbol in dict.fromkeys(symbols) if symbol not in results]

        if symbols_to_fetch:
            try:
                batch_results = fetch_batch(symbols_to_fetch, time_budget_seconds=args.deadline_seconds)
                # One time for the batch, reported with each quote and stored
                # in the cache, so a quote read back from the cache later
                # reports the same time it did when it was fetched.
                fetched_at = time.time()
                for symbol, res in batch_results.items():
                    if res:
                        results[symbol] = with_fetch_time(with_provider_symbol(symbol, res), fetched_at)
                    elif args.json:
                        results[symbol] = None
                    else:
                        results[symbol] = fetch_single(symbol)
                # One cache write for the whole refresh. fetch_single's text
                # results are not quotes, so they were never cached.
                update_cache(batch_results, drop=unusable, fetched_at=fetched_at)
            except Exception as e:
                error_str = str(e)
                output_error('NETWORK_ERROR', f'Network error: {str(e)}')
                sys.exit(1)

        if args.json:
            envelopes = []
            for symbol in symbols:
                result = results.get(symbol)
                if is_valid_quote(result):
                    envelopes.append({
                        'symbol': symbol,
                        'success': True,
                        'quote': result,
                    })
                else:
                    error_code = FAILURE_CAUSES.get(symbol, 'NO_DATA')
                    envelopes.append({
                        'symbol': symbol,
                        'success': False,
                        'error': {
                            'error_code': error_code,
                            'message': FAILURE_MESSAGES[error_code].format(symbol=symbol),
                        },
                    })
            print_json(envelopes)
        elif len(symbols) == 1:
            symbol = symbols[0]
            res = results.get(symbol)
            if res:
                if isinstance(res, dict):
                    timestamp_str = datetime.fromtimestamp(res['timestamp']).strftime('%Y-%m-%d %H:%M:%S%z')
                    close_price = res['price']
                    prev_close = res['previousClose']
                    print(f"{symbol} @ {timestamp_str} | 5m Low: {close_price:.2f}, High: {close_price:.2f}, Close: {close_price:.2f}, PrevClose: {prev_close:.2f}")
                else:
                    timestamp_str, low_price, high_price, close_price, prev_close = res
                    print(f"{symbol} @ {timestamp_str} | 5m Low: {low_price:.2f}, High: {high_price:.2f}, Close: {close_price:.2f}, PrevClose: {prev_close:.2f}")
            else:
                output_error('NO_DATA', f'No data received for {symbol}', symbol=symbol)
        else:
            json_results = []
            for symbol in symbols:
                res = results.get(symbol)
                if res and isinstance(res, dict):
                    json_results.append(res)
                elif res:
                    timestamp_str, low_price, high_price, close_price, prev_close = res
                    json_results.append({
                        'symbol': symbol,
                        'price': close_price,
                        'previousClose': prev_close,
                        'timestamp': int(time.time())
                    })

            if json_results:
                print_json(json_results)
            else:
                output_error('NO_DATA', 'No data received for any symbols')

if __name__ == "__main__":
    main()
