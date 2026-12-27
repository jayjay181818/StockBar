import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from collections.abc import Mapping
from contextlib import ExitStack
from unittest import mock


SCRIPT_PATH = os.path.abspath(
    os.path.join(
        os.path.dirname(__file__),
        "..",
        "Stockbar",
        "Resources",
        "get_stock_data.py",
    )
)

def load_module(cache_path):
    os.environ["STOCKBAR_CACHE_FILE"] = cache_path
    spec = importlib.util.spec_from_file_location("stockbar_data_test", SCRIPT_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class StockDataContractTests(unittest.TestCase):
    def setUp(self):
        self.temp_directory = tempfile.TemporaryDirectory()
        self.cache_path = os.path.join(self.temp_directory.name, "cache.json")
        self.module = load_module(self.cache_path)

    def tearDown(self):
        self.temp_directory.cleanup()

    def test_missing_synced_key_does_not_fall_back_to_legacy_file(self):
        name = "FMP_API_KEY"
        with mock.patch.object(self.module, "CONFIG", {name: "local"}), mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(self.module.get_api_key(name, name), "local")
            os.environ["STOCKBAR_SYNCED_KEYS"] = "1"
            self.assertEqual(self.module.get_api_key(name, name), "")
            os.environ[name] = ""
            self.assertEqual(self.module.get_api_key(name, name), "")
            os.environ[name] = "cloud"
            self.assertEqual(self.module.get_api_key(name, name), "cloud")

    def test_twelve_data_ftse_alias_is_provider_specific(self):
        self.assertEqual(self.module.handle_twelvedata_symbol("^FTSE"), ("FTSE", None))
        self.assertEqual(self.module.resolve_symbol_alias("^FTSE"), "^FTSE")

    def test_lon_suffix_is_stripped_only_at_the_end(self):
        self.assertEqual(self.module.handle_twelvedata_symbol("ABC.LON"), ("ABC", "LSE"))
        self.assertEqual(self.module.handle_twelvedata_symbol("LLOY.L"), ("LLOY", "LSE"))
        self.assertEqual(self.module.handle_lse_symbol("ABC.LON"), "ABC.L")
        self.assertEqual(self.module.handle_lse_symbol("A.LSE.L"), "A.LSE.L")

    def test_configured_alias_is_resolved_by_provider_symbol_helpers(self):
        self.module.SYMBOL_ALIASES["MYUK"] = "REAL.L"
        self.assertEqual(self.module.handle_lse_symbol("myuk"), "REAL.L")
        self.assertEqual(self.module.handle_twelvedata_symbol("MYUK"), ("REAL", "LSE"))

    def test_market_state_prefers_reported_state(self):
        from datetime import datetime
        saturday = datetime(2026, 7, 25, 11, 0)
        self.assertEqual(self.module.resolve_market_state("REGULAR", "CLOSED", saturday), "REGULAR")
        self.assertEqual(self.module.resolve_market_state("postpost", "REGULAR", saturday), "CLOSED")
        self.assertEqual(self.module.resolve_market_state("PRE", "CLOSED", saturday), "PRE")

    def test_market_state_is_closed_at_weekends_without_a_reported_state(self):
        from datetime import datetime
        saturday = datetime(2026, 7, 25, 11, 0)
        friday = datetime(2026, 7, 24, 11, 0)
        self.assertEqual(self.module.resolve_market_state(None, "REGULAR", saturday), "CLOSED")
        self.assertEqual(self.module.resolve_market_state("UNKNOWN", "REGULAR", saturday), "CLOSED")
        self.assertEqual(self.module.resolve_market_state(None, "REGULAR", friday), "REGULAR")

    def test_legacy_cache_moves_once_to_default_location_only(self):
        root = self.temp_directory.name
        default_file = os.path.join(root, "Caches", "stockbar-cache", "quote_cache.json")
        legacy_file = os.path.join(root, ".stockbar_cache.json")
        with open(legacy_file, "w") as handle:
            handle.write("{}")
        with open(legacy_file + ".lock", "w"):
            pass

        injected = os.path.join(root, "other.json")
        self.assertFalse(self.module.migrate_legacy_cache(injected, default_file, legacy_file))
        self.assertTrue(os.path.exists(legacy_file))

        self.assertTrue(self.module.migrate_legacy_cache(default_file, default_file, legacy_file))
        self.assertTrue(os.path.exists(default_file))
        self.assertFalse(os.path.exists(legacy_file))
        self.assertFalse(os.path.exists(legacy_file + ".lock"))

        with open(legacy_file, "w") as handle:
            handle.write("newer")
        self.assertFalse(self.module.migrate_legacy_cache(default_file, default_file, legacy_file))
        with open(default_file) as handle:
            self.assertEqual(handle.read(), "{}")

    def test_quote_cache_seconds_is_bounded_by_app_refresh_interval(self):
        self.assertEqual(self.module.quote_cache_seconds(None), 300)
        self.assertEqual(self.module.quote_cache_seconds("54"), 54)
        self.assertEqual(self.module.quote_cache_seconds("5"), 15)
        self.assertEqual(self.module.quote_cache_seconds("9000"), 300)
        self.assertEqual(self.module.quote_cache_seconds("abc"), 300)

    def test_redaction_is_idempotent(self):
        once = self.module.sanitize_log_message("TOKEN=secret [REDACTED]]]")
        self.assertEqual(once, "TOKEN=[REDACTED] [REDACTED]")
        self.assertEqual(self.module.sanitize_log_message(once), once)

    def test_quote_validation_rejects_missing_or_non_finite_financial_values(self):
        valid = {
            "symbol": "^GSPC",
            "price": 7428.78,
            "regularMarketPrice": 7428.78,
            "previousClose": 7415.32,
            "timestamp": 1785300000,
        }
        self.assertTrue(self.module.is_valid_quote(valid))

        for field, invalid_value in (
            ("price", float("nan")),
            ("regularMarketPrice", None),
            ("previousClose", None),
            ("previousClose", 0),
            ("timestamp", 0),
        ):
            candidate = dict(valid)
            candidate[field] = invalid_value
            self.assertFalse(self.module.is_valid_quote(candidate), field)

        self.assertEqual(self.module.update_cache({"^GSPC": {**valid, "previousClose": None}}), [])
        self.assertEqual(self.module.get_cached_quotes(["^GSPC"]), ({}, []))
        self.assertFalse(os.path.exists(self.cache_path))

    def test_invalid_provider_quote_falls_through_to_next_provider(self):
        invalid_yfinance = {
            "symbol": "^GSPC",
            "price": 7428.78,
            "regularMarketPrice": 7428.78,
            "previousClose": None,
            "timestamp": 1785300000,
        }
        valid_twelve_data = {
            **invalid_yfinance,
            "previousClose": 7415.32,
        }

        with ExitStack() as stack:
            stack.enter_context(mock.patch.object(
                self.module,
                "apply_previous_close_backfill",
                side_effect=lambda _, quote: quote,
            ))
            stack.enter_context(mock.patch.object(
                self.module,
                "fetch_real_time_quote_yfinance",
                return_value=invalid_yfinance,
            ))
            stack.enter_context(mock.patch.object(
                self.module,
                "fetch_real_time_quote_twelvedata",
                return_value=valid_twelve_data,
            ))
            fmp_fetch = stack.enter_context(mock.patch.object(
                self.module,
                "fetch_real_time_quote_fmp",
            ))
            result = self.module.fetch_real_time_quote("^GSPC")

        self.assertEqual(result, valid_twelve_data)
        fmp_fetch.assert_not_called()

    # Good test: caught this: the symbol helper did not load in a second Python process (2026-12-12).
    def test_cache_updates_survive_concurrent_processes(self):
        processes = []
        for index in range(8):
            code = (
                "import importlib.util;"
                f"s=importlib.util.spec_from_file_location('m',{SCRIPT_PATH!r});"
                "m=importlib.util.module_from_spec(s);s.loader.exec_module(m);"
                f"m.update_cache({{'SYM{index}':{{'symbol':'SYM{index}',"
                f"'price':{index + 1}.0,'regularMarketPrice':{index + 1}.0,"
                f"'previousClose':{index + 0.5},'timestamp':1785300000}}}})"
            )
            environment = os.environ.copy()
            environment["STOCKBAR_CACHE_FILE"] = self.cache_path
            processes.append(subprocess.Popen([sys.executable, "-c", code], env=environment))

        for process in processes:
            self.assertEqual(process.wait(timeout=30), 0)

        with open(self.cache_path, "r") as cache_file:
            cache = json.load(cache_file)
        self.assertEqual({f"SYM{index}" for index in range(8)}, set(cache))




class _FakeHistory:
    def __init__(self, rows):
        self.rows = rows
        self.empty = not rows

    def iterrows(self):
        return iter(self.rows)


class _FakeTicker:
    def __init__(self, rows, currency):
        self._rows = rows
        self.history_metadata = {"currency": currency} if currency else {}
        self.fast_info = {}
        self.info = {}

    def history(self, **_kwargs):
        return _FakeHistory(self._rows)


class HistoricalCurrencyTests(unittest.TestCase):
    def setUp(self):
        self.temp_directory = tempfile.TemporaryDirectory()
        self.module = load_module(os.path.join(self.temp_directory.name, "cache.json"))

    def tearDown(self):
        self.temp_directory.cleanup()

    def yfinance_prices(self, symbol, currency):
        from datetime import datetime as real_datetime, timezone

        rows = [
            (real_datetime(2026, 11, 3, 10, tzinfo=timezone.utc), {"Open": 1000.0, "Close": 1010.0}),
            (real_datetime(2026, 11, 3, 11, tzinfo=timezone.utc), {"Open": 1010.0, "Close": 1020.0}),
        ]
        fake_yf = mock.Mock()
        fake_yf.Ticker.return_value = _FakeTicker(rows, currency)
        with mock.patch.object(self.module, "YFINANCE_AVAILABLE", True), \
                mock.patch.object(self.module, "yf", fake_yf, create=True):
            data = self.module.fetch_historical_data_yfinance(symbol, "2026-11-03", "2026-11-03")
        return [(point["price"], point["previousClose"]) for point in data]

    def fmp_prices(self, symbol, currency):
        response = {"historical": [{"date": "2026-11-03", "open": 1000.0, "close": 1010.0}]}
        if currency:
            response["currency"] = currency
        with mock.patch.object(self.module, "make_fmp_request", return_value=response):
            data = self.module.fetch_historical_data_fmp(symbol, "2026-11-03", "2026-11-03")
        return [(point["price"], point["previousClose"]) for point in data]

    def test_pence_quoted_london_history_is_divided_by_100(self):
        self.assertEqual(self.yfinance_prices("VOD.L", "GBp"), [(10.1, 10.0), (10.2, 10.1)])
        self.assertEqual(self.fmp_prices("VOD.L", "GBX"), [(10.1, 10.0)])

    def test_pound_and_dollar_quoted_london_history_keeps_its_scale(self):
        self.assertEqual(self.yfinance_prices("CSPX.L", "USD"), [(1010.0, 1000.0), (1020.0, 1010.0)])
        self.assertEqual(self.yfinance_prices("III.L", "GBP"), [(1010.0, 1000.0), (1020.0, 1010.0)])
        self.assertEqual(self.fmp_prices("CSPX.L", "USD"), [(1010.0, 1000.0)])

    def test_missing_currency_falls_back_to_the_london_suffix_rule(self):
        self.assertEqual(self.yfinance_prices("VOD.L", None), [(10.1, 10.0), (10.2, 10.1)])
        self.assertEqual(self.yfinance_prices("AAPL", None), [(1010.0, 1000.0), (1020.0, 1010.0)])
        self.assertEqual(self.fmp_prices("VOD.L", None), [(10.1, 10.0)])

    # Good test: guards the fix for a London price read as pounds instead of pence (2026-12-12).
    def test_missing_currency_fallback_uses_resolved_direct_legacy_and_configured_symbols(self):
        self.module.SYMBOL_ALIASES["MYUK"] = "REAL.L"
        self.module.SYMBOL_ALIASES["REAL.L"] = "OTHER"
        for symbol in ("VOD.L", "VOD.XC", "MYUK"):
            with self.subTest(symbol=symbol):
                self.assertEqual(self.module.normalize_currency(None, symbol), ("GBP", True))
                self.assertEqual(self.module.normalize_currency("GBp", symbol), ("GBP", True))
                self.assertEqual(self.module.normalize_currency("GBP", symbol), ("GBP", False))

    # Good test: guards the fix for quotes and candles using different listings for one ticker (2026-12-12).
    def test_historical_alias_is_resolved_once_for_provider_and_unit_fallback(self):
        from datetime import datetime, timezone

        self.module.SYMBOL_ALIASES.update({"MYUK": "REAL.L", "REAL.L": "OTHER"})
        fake_yf = mock.Mock()
        fake_yf.Ticker.return_value = _FakeTicker([
            (datetime(2026, 11, 3, 10, tzinfo=timezone.utc), {"Open": 1000.0, "Close": 1010.0}),
            (datetime(2026, 11, 3, 11, tzinfo=timezone.utc), {"Open": 1010.0, "Close": 1020.0}),
        ], None)
        with mock.patch.object(self.module, "YFINANCE_AVAILABLE", True), \
                mock.patch.object(self.module, "yf", fake_yf, create=True):
            history = self.module.fetch_historical_data("MYUK", "2026-11-03", "2026-11-03")

        fake_yf.Ticker.assert_called_once_with("REAL.L")
        self.assertEqual([point["symbol"] for point in history], ["MYUK", "MYUK"])
        self.assertEqual([point["price"] for point in history], [10.1, 10.2])


class ExchangeDateTests(unittest.TestCase):
    def setUp(self):
        self.temp_directory = tempfile.TemporaryDirectory()
        self.module = load_module(os.path.join(self.temp_directory.name, "cache.json"))

    def tearDown(self):
        self.temp_directory.cleanup()

    def test_uses_the_exchange_timezone_not_the_local_date(self):
        from datetime import datetime as real_datetime, timezone
        from zoneinfo import ZoneInfo

        # 01:30 UTC on 15 Nov is still 14 Nov in New York.
        instant = real_datetime(2026, 11, 15, 1, 30, tzinfo=timezone.utc)

        class FixedDatetime(real_datetime):
            @classmethod
            def now(cls, tz=None):
                return instant.astimezone(tz) if tz else instant.replace(tzinfo=None)

        index = mock.Mock(tz=ZoneInfo("America/New_York"))
        with mock.patch.object(self.module, "datetime", FixedDatetime):
            self.assertEqual(self.module.exchange_today(index, "AAPL").isoformat(), "2026-11-14")

    def test_index_without_timezone_falls_back_to_market_date(self):
        index = mock.Mock(tz=None)
        with mock.patch.object(self.module, "market_date_for_symbol", return_value="2026-11-14"):
            self.assertEqual(self.module.exchange_today(index, "VOD.L").isoformat(), "2026-11-14")


class PreviousCloseTests(unittest.TestCase):
    def setUp(self):
        self.temp_directory = tempfile.TemporaryDirectory()
        self.module = load_module(os.path.join(self.temp_directory.name, "cache.json"))

    def tearDown(self):
        self.temp_directory.cleanup()

    def test_open_session_compares_with_the_last_completed_close(self):
        pick = self.module.previous_close_for_quote
        self.assertEqual(pick([98.0, 100.0], True, False), 100.0)

    def test_weekend_and_before_the_open_compare_with_the_close_before(self):
        # The regular price is then the last completed close itself.
        pick = self.module.previous_close_for_quote
        self.assertEqual(pick([98.0, 100.0], False, False), 98.0)

    def test_pre_market_price_compares_with_the_last_completed_close(self):
        pick = self.module.previous_close_for_quote
        self.assertEqual(pick([98.0, 100.0], False, True), 100.0)

    def test_short_history_falls_back(self):
        pick = self.module.previous_close_for_quote
        self.assertEqual(pick([100.0], False, False), 100.0)
        self.assertEqual(pick([], False, False, fallback=7.0), 7.0)

    def test_only_a_missing_previous_close_needs_a_history_lookup(self):
        needs = self.module.needs_prev_close_backfill
        self.assertFalse(needs("VOD.L", 1.0, 1.0, "GBP"))
        self.assertTrue(needs("VOD.L", 1.0, None, "GBP"))
        self.assertTrue(needs("AAPL", 1.0, float("nan"), "USD"))


class _DailyColumn:
    def __init__(self, values):
        self._values = values

    def tolist(self):
        return list(self._values)


class _DailyIndex:
    """`index.to_series().dt.date < day`, as the quote paths filter completed days."""
    tz = None

    def __init__(self, dates, tz=None):
        self._dates = dates
        self.tz = tz

    def to_series(self):
        return self

    @property
    def dt(self):
        return self

    @property
    def date(self):
        return self

    def __lt__(self, other):
        return [day < other for day in self._dates]

    def __eq__(self, other):
        return [day == other for day in self._dates]

    def tolist(self):
        return list(self._dates)


class _DailyFrame:
    """The few parts of a yfinance daily history the quote paths read."""

    def __init__(self, rows, tz=None):
        self._rows = list(rows)
        self.empty = not self._rows
        self.index = _DailyIndex([day for day, _ in self._rows], tz)

    def __len__(self):
        return len(self._rows)

    def sort_index(self):
        return _DailyFrame(sorted(self._rows), self.index.tz)

    def __getitem__(self, key):
        if key == "Close":
            return _DailyColumn([close for _, close in self._rows])
        return _DailyFrame([row for row, keep in zip(self._rows, key) if keep], self.index.tz)

    @property
    def iloc(self):
        rows = self._rows

        class _Rows:
            def __getitem__(self, position):
                return {"Close": rows[position][1]}

        return _Rows()


class _IntradayFrame:
    def __init__(self, timestamp, close):
        self.empty = False
        self.index = [timestamp]
        self._row = {"Close": close}

    @property
    def iloc(self):
        row = self._row

        class _Rows:
            def __getitem__(self, _position):
                return row

        return _Rows()


class _ReadOnlyMetadata(Mapping):
    def __init__(self, values):
        self._values = dict(values)

    def __getitem__(self, key):
        return self._values[key]

    def __iter__(self):
        return iter(self._values)

    def __len__(self):
        return len(self._values)


class _InfoFailsTicker:
    """The chart history answers and names its currency, but `info` raises."""

    def __init__(self, currency):
        from datetime import date

        self._rows = [(date(2026, 1, 5), 1000.0), (date(2026, 1, 6), 1010.0)]
        self.history_metadata = _ReadOnlyMetadata({"currency": currency})
        self.fast_info = {"last_price": 1010.0}

    @property
    def info(self):
        raise RuntimeError("quoteSummary request failed")

    def history(self, interval="1d", **_kwargs):
        return _DailyFrame(self._rows if interval == "1d" else [])


class InfoFailureCurrencyTests(unittest.TestCase):
    """When `ticker.info` fails after the chart succeeded, the chart's currency
    still decides whether prices are in pence."""

    def setUp(self):
        self.temp_directory = tempfile.TemporaryDirectory()
        self.module = load_module(os.path.join(self.temp_directory.name, "cache.json"))

    def tearDown(self):
        self.temp_directory.cleanup()

    def call(self, function, symbol, currency):
        fake_yf = mock.Mock()
        fake_yf.Ticker.side_effect = lambda _symbol: _InfoFailsTicker(currency)
        with mock.patch.object(self.module, "YFINANCE_AVAILABLE", True), \
                mock.patch.object(self.module, "yf", fake_yf, create=True), \
                mock.patch.object(self.module, "log_error"):
            return function(symbol)

    def test_previous_close_of_a_pound_quoted_london_listing_is_not_divided(self):
        self.assertEqual(self.call(self.module.fetch_previous_close_yfinance, "III.L", "GBP"), 1010.0)
        self.assertEqual(self.call(self.module.fetch_previous_close_yfinance, "VOD.L", "GBp"), 10.1)

    def test_info_that_is_a_mapping_but_not_a_dict_still_gives_the_currency(self):
        class NoChart:
            @property
            def history_metadata(self):
                raise RuntimeError("no chart")

        info = _ReadOnlyMetadata({"currency": "GBP", "financialCurrency": "USD"})
        self.assertEqual(self.module.trading_currency(NoChart(), info), "GBP")

    def test_real_time_quote_of_a_pound_quoted_london_listing_is_not_divided(self):
        quote = self.call(self.module.fetch_real_time_quote_yfinance, "III.L", "GBP")
        self.assertEqual(quote["currency"], "GBP")
        self.assertEqual(quote["regularMarketPrice"], 1010.0)
        self.assertEqual(quote["previousClose"], 1000.0, "the close before the last completed one")
        pence = self.call(self.module.fetch_real_time_quote_yfinance, "VOD.L", "GBp")
        self.assertEqual(pence["currency"], "GBP")
        self.assertEqual(pence["regularMarketPrice"], 10.1)

    # Good test: guards the fix for a London price read as pounds instead of pence (2026-12-12).
    def test_missing_currency_quote_uses_legacy_and_configured_london_resolution(self):
        self.module.SYMBOL_ALIASES.update({"MYUK": "REAL.L", "REAL.L": "OTHER"})
        for symbol in ("VOD.XC", "MYUK"):
            with self.subTest(symbol=symbol):
                quote = self.call(self.module.fetch_real_time_quote_yfinance, symbol, None)
                self.assertEqual(quote["currency"], "GBP")
                self.assertEqual((quote["price"], quote["previousClose"]), (10.1, 10.0))


class QuoteBatchTests(unittest.TestCase):
    def setUp(self):
        self.temp_directory = tempfile.TemporaryDirectory()
        self.module = load_module(os.path.join(self.temp_directory.name, "cache.json"))
        self.module.REQUEST_SPACING_SECONDS = 0

    def tearDown(self):
        self.temp_directory.cleanup()

    @staticmethod
    def quote(symbol):
        return {"symbol": symbol, "price": 10.0, "previousClose": 9.0, "timestamp": 1_800_000_000}

    def test_a_hung_symbol_costs_only_itself(self):
        import threading

        release = threading.Event()
        self.addCleanup(release.set)

        def fetch(symbol):
            if symbol == "SLOW":
                release.wait(5)
                return None
            return self.quote(symbol)

        self.module.SYMBOL_DEADLINE_SECONDS = 0.05
        with mock.patch.object(self.module, "fetch_real_time_quote", side_effect=fetch):
            results = self.module.fetch_batch(["AAA", "SLOW", "BBB"])

        self.assertEqual(results["AAA"]["price"], 10.0)
        self.assertEqual(results["BBB"]["price"], 10.0)
        self.assertIsNone(results["SLOW"])
        self.assertEqual(self.module.FAILURE_CAUSES, {"SLOW": "TIMEOUT"})

    def test_an_exhausted_budget_reports_the_rest_as_timed_out(self):
        with mock.patch.object(self.module, "fetch_real_time_quote", side_effect=self.quote) as fetch:
            results = self.module.fetch_batch(["AAA", "BBB"], time_budget_seconds=0.5)

        fetch.assert_not_called()
        self.assertEqual(results, {"AAA": None, "BBB": None})
        self.assertEqual(self.module.FAILURE_CAUSES, {"AAA": "TIMEOUT", "BBB": "TIMEOUT"})

    def test_a_logged_provider_failure_becomes_the_symbol_error_code(self):
        def fetch(symbol):
            if symbol == "LIMITED":
                self.module.log_error("yfinance fetch failed for LIMITED: Too Many Requests. Rate limited.")
            elif symbol == "OFFLINE":
                self.module.log_error("Request failed via requests: Max retries exceeded")
            return None

        with mock.patch.object(self.module, "fetch_real_time_quote", side_effect=fetch):
            self.module.fetch_batch(["LIMITED", "OFFLINE", "UNKNOWN"])

        self.assertEqual(self.module.FAILURE_CAUSES, {"LIMITED": "RATE_LIMIT", "OFFLINE": "NETWORK_ERROR"})

    def test_failures_logged_outside_a_fetch_are_not_attributed(self):
        self.module.log_error("HTTP Error 429")
        self.assertEqual(self.module.FAILURE_CAUSES, {})

    def test_retired_providers_in_the_priority_list_are_skipped(self):
        self.module.CONFIG["DATA_SOURCE_PRIORITY"] = ["stooq", "yfinance"]
        history = [{"symbol": "AAPL", "price": 1.0}]
        with mock.patch.object(self.module, "YFINANCE_AVAILABLE", True), \
                mock.patch.object(self.module, "fetch_historical_data_yfinance", return_value=history):
            self.assertEqual(self.module.fetch_historical_data("AAPL", "2026-01-01", "2026-01-31"), history)


class ProviderHousekeepingTests(unittest.TestCase):
    def setUp(self):
        self.temp_directory = tempfile.TemporaryDirectory()
        self.cache_path = os.path.join(self.temp_directory.name, "cache.json")
        self.module = load_module(self.cache_path)

    def tearDown(self):
        self.temp_directory.cleanup()

    def test_exchange_time_zone_follows_the_suffix(self):
        zone = self.module.market_timezone_name
        self.assertEqual(zone("VOD.L"), "Europe/London")
        self.assertEqual(zone("SAP.DE"), "Europe/Berlin")
        self.assertEqual(zone("7203.T"), "Asia/Tokyo")
        self.assertEqual(zone("shop.to"), "America/Toronto")
        self.assertEqual(zone("AAPL"), "America/New_York")
        self.assertEqual(zone("BRK.B"), "America/New_York")
        self.assertEqual(zone("^GSPC"), "America/New_York")

    def test_clock_state_uses_each_exchange_s_hours(self):
        from datetime import datetime
        state = self.module.clock_market_state
        self.assertEqual(state("VOD.L", datetime(2026, 7, 22, 7, 30)), "PRE")
        self.assertEqual(state("VOD.L", datetime(2026, 7, 22, 16, 29)), "REGULAR")
        self.assertEqual(state("VOD.L", datetime(2026, 7, 22, 17, 30)), "CLOSED")
        self.assertEqual(state("AAPL", datetime(2026, 7, 22, 9, 29)), "PRE")
        self.assertEqual(state("AAPL", datetime(2026, 7, 22, 9, 30)), "REGULAR")
        self.assertEqual(state("AAPL", datetime(2026, 7, 22, 19, 59)), "POST")
        self.assertEqual(state("SAP.DE", datetime(2026, 7, 22, 8, 59)), "CLOSED")
        self.assertEqual(state("SAP.DE", datetime(2026, 7, 22, 12, 0)), "REGULAR")

    def test_trading_currency_never_uses_the_accounts_currency(self):
        class Ticker:
            history_metadata = {"currency": "GBp"}

        class NoMetadata:
            @property
            def history_metadata(self):
                raise RuntimeError("no chart")

        class ReadOnlyMetadata(Mapping):
            # yfinance 1.8's HistoryMetadata: a Mapping, not a dict.
            def __getitem__(self, key):
                return {"currency": "GBp"}[key]

            def __iter__(self):
                return iter(("currency",))

            def __len__(self):
                return 1

        class MappingTicker:
            history_metadata = ReadOnlyMetadata()

        currency = self.module.trading_currency
        self.assertEqual(currency(MappingTicker(), {"financialCurrency": "USD"}), "GBp")
        self.assertEqual(currency(Ticker(), {"currency": "EUR", "financialCurrency": "USD"}), "EUR")
        self.assertEqual(currency(Ticker(), {"financialCurrency": "USD"}), "GBp")
        self.assertIsNone(currency(NoMetadata(), {"financialCurrency": "USD"}))

    def test_old_cache_entries_are_pruned(self):
        now = 1_800_000_000
        week = self.module.CACHE_ENTRY_MAX_AGE_SECONDS
        day = self.module.PREV_CLOSE_CACHE_MAX_AGE_SECONDS
        cache = {
            "OLD": {"timestamp": now - week - 1, "result": {}},
            "NEW": {"timestamp": now - 60, "result": {}},
            "BROKEN": "not an entry",
            self.module.PREV_CLOSE_CACHE_KEY: {
                "OLD": {"timestamp": now - day - 1, "value": 1.0},
                "NEW": {"timestamp": now - 60, "value": 1.0},
            },
            self.module.PROVIDER_COOLDOWN_KEY: {"twelvedata": now + 30},
        }
        self.assertEqual(self.module.prune_cache(cache, now=now), 3)
        self.assertEqual(
            sorted(cache),
            sorted(["NEW", self.module.PREV_CLOSE_CACHE_KEY, self.module.PROVIDER_COOLDOWN_KEY]),
        )
        self.assertEqual(list(cache[self.module.PREV_CLOSE_CACHE_KEY]), ["NEW"])

    def test_twelve_data_pauses_after_its_allowance_is_used_up(self):
        calls = []

        def refused(url, params):
            calls.append(url)
            return {"code": 429, "status": "error", "message": "out of credits"}

        with mock.patch.object(self.module, "make_request", refused):
            self.assertIsNone(self.module.twelvedata_request("https://example.invalid/quote", {}))
            self.assertIsNone(self.module.twelvedata_request("https://example.invalid/quote", {}))
        self.assertEqual(len(calls), 1)
        self.assertGreater(self.module.provider_cooldown_remaining("twelvedata"), 0)

        later = self.module.time.time() + self.module.TWELVE_DATA_COOLDOWN_SECONDS + 1
        self.assertEqual(self.module.provider_cooldown_remaining("twelvedata", now=later), 0)

    def test_twelve_data_passes_other_answers_through(self):
        with mock.patch.object(self.module, "make_request", lambda url, params: {"close": "1.0"}):
            self.assertEqual(self.module.twelvedata_request("https://example.invalid/quote", {}), {"close": "1.0"})
        self.assertEqual(self.module.provider_cooldown_remaining("twelvedata"), 0)


class FallbackChainTests(unittest.TestCase):
    """Which provider is asked, in what order, and what happens when one fails."""

    def setUp(self):
        self.temp_directory = tempfile.TemporaryDirectory()
        self.cache_path = os.path.join(self.temp_directory.name, "cache.json")
        self.module = load_module(self.cache_path)
        self.module.CONFIG.pop("DATA_SOURCE_PRIORITY", None)

    def tearDown(self):
        self.temp_directory.cleanup()

    def patched_history(self, yfinance=None, fmp=None, twelvedata=None):
        """Replaces the three history providers; a value may be an exception to raise."""
        asked = []

        def provider(name, answer):
            def fetch(symbol, start, end):
                asked.append(name)
                if isinstance(answer, Exception):
                    raise answer
                return answer
            return fetch

        stack = ExitStack()
        stack.enter_context(mock.patch.object(self.module, "YFINANCE_AVAILABLE", True))
        stack.enter_context(mock.patch.object(
            self.module, "fetch_historical_data_yfinance", provider("yfinance", yfinance)))
        stack.enter_context(mock.patch.object(
            self.module, "fetch_historical_data_fmp", provider("fmp", fmp)))
        stack.enter_context(mock.patch.object(
            self.module, "fetch_historical_data_twelvedata", provider("twelvedata", twelvedata)))
        return stack, asked

    def test_priority_defaults_and_accepts_a_list_or_json_text(self):
        self.assertEqual(self.module.get_fetch_priority("AAPL"), ["yfinance", "fmp"])
        self.module.CONFIG["DATA_SOURCE_PRIORITY"] = ["fmp", "yfinance"]
        self.assertEqual(self.module.get_fetch_priority("AAPL"), ["fmp", "yfinance"])
        self.module.CONFIG["DATA_SOURCE_PRIORITY"] = '["twelvedata", "fmp"]'
        self.assertEqual(self.module.get_fetch_priority("AAPL"), ["twelvedata", "fmp"])
        self.module.CONFIG["DATA_SOURCE_PRIORITY"] = "fmp"
        self.assertEqual(self.module.get_fetch_priority("AAPL"), ["fmp"])
        self.module.CONFIG["DATA_SOURCE_PRIORITY"] = 7
        self.assertEqual(self.module.get_fetch_priority("AAPL"), ["yfinance", "fmp"])

    def test_history_stops_at_the_first_provider_with_data(self):
        history = [{"symbol": "AAPL", "price": 1.0}]
        stack, asked = self.patched_history(yfinance=history, fmp=[{"symbol": "AAPL", "price": 9.0}])
        with stack:
            self.assertEqual(self.module.fetch_historical_data("AAPL", "2026-01-01", "2026-01-31"), history)
        self.assertEqual(asked, ["yfinance"])

    def test_history_falls_through_empty_and_failing_providers_in_order(self):
        history = [{"symbol": "AAPL", "price": 3.0}]
        stack, asked = self.patched_history(
            yfinance=[], fmp=RuntimeError("HTTP Error 403: Forbidden"), twelvedata=history)
        with stack:
            self.assertEqual(self.module.fetch_historical_data("AAPL", "2026-01-01", "2026-01-31"), history)
        self.assertEqual(asked, ["yfinance", "fmp", "twelvedata"])

    def test_history_follows_the_configured_order_and_adds_the_rest_once(self):
        self.module.CONFIG["DATA_SOURCE_PRIORITY"] = ["FMP", "fmp", "twelvedata"]
        stack, asked = self.patched_history()
        with stack:
            self.assertIsNone(self.module.fetch_historical_data("AAPL", "2026-01-01", "2026-01-31"))
        self.assertEqual(asked, ["fmp", "twelvedata", "yfinance"])

    def test_history_skips_yfinance_when_it_is_not_installed(self):
        history = [{"symbol": "AAPL", "price": 2.0}]
        stack, asked = self.patched_history(yfinance=[{"symbol": "AAPL", "price": 1.0}], fmp=history)
        with stack, mock.patch.object(self.module, "YFINANCE_AVAILABLE", False):
            self.assertEqual(self.module.fetch_historical_data("AAPL", "2026-01-01", "2026-01-31"), history)
        self.assertEqual(asked, ["fmp"])

    def test_history_for_an_alias_is_fetched_by_the_alias_and_returned_under_the_name_asked_for(self):
        seen = []

        def yfinance(symbol, start, end):
            seen.append(symbol)
            return [{"symbol": symbol, "price": 1.0}]

        with mock.patch.object(self.module, "YFINANCE_AVAILABLE", True), \
                mock.patch.object(self.module, "resolve_symbol_alias", lambda symbol: "REAL.L"), \
                mock.patch.object(self.module, "fetch_historical_data_yfinance", yfinance):
            result = self.module.fetch_historical_data("ALIAS", "2026-01-01", "2026-01-31")
        self.assertEqual(seen, ["REAL.L"])
        self.assertEqual(result, [{"symbol": "ALIAS", "price": 1.0}])

    def quote(self, price):
        return {"symbol": "AAPL", "price": price, "previousClose": price - 1,
                "timestamp": 1_800_000_000, "currency": "USD"}

    def test_quotes_try_yfinance_then_twelve_data_then_fmp(self):
        asked = []

        def provider(name, answer):
            def fetch(symbol):
                asked.append(name)
                return answer
            return fetch

        with mock.patch.object(self.module, "YFINANCE_AVAILABLE", True), \
                mock.patch.object(self.module, "fetch_real_time_quote_yfinance", provider("yfinance", None)), \
                mock.patch.object(self.module, "fetch_real_time_quote_twelvedata",
                                  provider("twelvedata", {"symbol": "AAPL", "price": float("nan")})), \
                mock.patch.object(self.module, "fetch_real_time_quote_fmp", provider("fmp", self.quote(10.0))), \
                mock.patch.object(self.module, "fetch_previous_close_from_history", return_value=None) as history:
            result = self.module.fetch_real_time_quote("AAPL")
        history.assert_not_called()
        self.assertEqual(asked, ["yfinance", "twelvedata", "fmp"])
        self.assertEqual(result["price"], 10.0)

    def test_fmp_quote_in_pence_is_converted_once_and_bad_prices_are_refused(self):
        answer = [{"price": 1250.0, "previousClose": 1240.0, "timestamp": 1_800_000_000, "currency": "GBp"}]
        with mock.patch.object(self.module, "make_fmp_request", return_value=answer):
            quote = self.module.fetch_real_time_quote_fmp("VOD.L")
        self.assertEqual((quote["price"], quote["previousClose"], quote["currency"]), (12.5, 12.4, "GBP"))

        for bad in ([], None, [{"price": 0, "previousClose": 5}], [{"price": 5, "previousClose": 0}]):
            with mock.patch.object(self.module, "make_fmp_request", return_value=bad):
                self.assertIsNone(self.module.fetch_real_time_quote_fmp("AAPL"))

    def test_twelve_data_quote_needs_a_key_and_both_prices(self):
        with mock.patch.object(self.module, "TWELVE_DATA_API_KEY", ""):
            self.assertIsNone(self.module.fetch_real_time_quote_twelvedata("AAPL"))

        with mock.patch.object(self.module, "TWELVE_DATA_API_KEY", "k"):
            with mock.patch.object(self.module, "twelvedata_request", return_value={
                    "close": "101.5", "previous_close": "100", "timestamp": "1800000000", "currency": "USD"}):
                quote = self.module.fetch_real_time_quote_twelvedata("AAPL")
            self.assertEqual((quote["price"], quote["previousClose"], quote["timestamp"]),
                             (101.5, 100.0, 1_800_000_000))

            for bad in (None, {"status": "error", "message": "no"}, {"close": "1.0"}, {"close": "x", "previous_close": "1"}):
                with mock.patch.object(self.module, "twelvedata_request", return_value=bad):
                    self.assertIsNone(self.module.fetch_real_time_quote_twelvedata("AAPL"))


class CommandLineTests(unittest.TestCase):
    """What each way of calling the script prints, with the providers replaced."""

    def setUp(self):
        self.temp_directory = tempfile.TemporaryDirectory()
        self.cache_path = os.path.join(self.temp_directory.name, "cache.json")
        self.module = load_module(self.cache_path)

    def tearDown(self):
        self.temp_directory.cleanup()

    def run_main(self, *arguments):
        """Runs main() and returns (exit code or None, parsed stdout or raw text)."""
        import contextlib
        import io
        output = io.StringIO()
        code = None
        with mock.patch.object(sys, "argv", ["get_stock_data.py", *arguments]), \
                contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()):
            try:
                self.module.main()
            except SystemExit as exit_request:
                code = exit_request.code
        text = output.getvalue().strip()
        try:
            return code, json.loads(text)
        except ValueError:
            return code, text

    def quote(self, symbol, price=10.0):
        return {"symbol": symbol, "price": price, "previousClose": price - 1,
                "previousCloseDate": "2027-01-14", "timestamp": 1_800_000_000, "currency": "USD"}

    def test_no_symbol_is_an_invalid_request(self):
        code, printed = self.run_main()
        self.assertEqual(code, 1)
        self.assertEqual(printed["error_code"], "INVALID_REQUEST")

    def test_historical_needs_a_symbol_and_both_dates(self):
        code, printed = self.run_main("--historical", "AAPL", "--start-date", "2026-01-01")
        self.assertEqual(code, 1)
        self.assertEqual(printed["error_code"], "INVALID_REQUEST")

    def test_historical_prints_the_data_or_no_data(self):
        history = [{"symbol": "AAPL", "price": 1.0, "timestamp": 1}]
        with mock.patch.object(self.module, "fetch_historical_data", return_value=history):
            code, printed = self.run_main("--historical", "AAPL", "--start-date", "2026-01-01", "--end-date", "2026-01-31")
        self.assertIsNone(code)
        self.assertEqual(printed, history)

        with mock.patch.object(self.module, "fetch_historical_data", return_value=None):
            code, printed = self.run_main("--historical", "AAPL", "--start-date", "2026-01-01", "--end-date", "2026-01-31")
        self.assertIsNone(code)
        self.assertEqual((printed["error_code"], printed["symbol"]), ("NO_DATA", "AAPL"))

    def test_historical_failures_are_named_by_cause(self):
        cases = {
            "connection timeout": "TIMEOUT",
            "Rate limit reached": "RATE_LIMIT",
            "HTTP Error 403: Forbidden": "API_KEY_RESTRICTED",
            "socket closed": "NETWORK_ERROR",
        }
        for message, expected in cases.items():
            with mock.patch.object(self.module, "fetch_historical_data", side_effect=RuntimeError(message)):
                code, printed = self.run_main(
                    "--historical", "AAPL", "--start-date", "2026-01-01", "--end-date", "2026-01-31")
            self.assertEqual(code, 1, message)
            self.assertEqual(printed["error_code"], expected, message)
        self.assertEqual(printed.get("retry_after"), None)

    def test_json_mode_reports_every_symbol_in_the_order_asked(self):
        def batch(symbols, time_budget_seconds=None):
            self.assertEqual(time_budget_seconds, 12.0)
            return {"AAPL": self.quote("AAPL"), "NOPE": None}

        with mock.patch.object(self.module, "fetch_batch", batch):
            code, printed = self.run_main("--json", "--deadline-seconds", "12", "nope", "aapl")
        self.assertIsNone(code)
        self.assertEqual([entry["symbol"] for entry in printed], ["NOPE", "AAPL"])
        self.assertEqual([entry["success"] for entry in printed], [False, True])
        self.assertEqual(printed[0]["error"]["error_code"], "NO_DATA")
        self.assertEqual(printed[1]["quote"]["price"], 10.0)

    def test_cached_quotes_are_not_fetched_again(self):
        self.module.update_cache({"AAPL": self.quote("AAPL", price=42.0)})

        def batch(symbols, time_budget_seconds=None):
            self.assertEqual(symbols, ["MSFT"])
            return {"MSFT": self.quote("MSFT", price=7.0)}

        with mock.patch.object(self.module, "fetch_batch", batch):
            code, printed = self.run_main("--json", "AAPL", "MSFT")
        self.assertIsNone(code)
        self.assertEqual([entry["quote"]["price"] for entry in printed], [42.0, 7.0])

    def stored(self):
        with open(self.cache_path, "r") as cache_file:
            return json.load(cache_file)

    def test_a_refresh_reads_and_writes_the_cache_file_once(self):
        self.module.update_cache({"OLD": self.quote("OLD")})
        symbols = [f"S{index}" for index in range(12)]
        fetch = mock.Mock(side_effect=lambda symbol, deadline: self.quote(symbol, price=3.0))
        with mock.patch.object(self.module, "REQUEST_SPACING_SECONDS", 0), \
                mock.patch.object(self.module, "fetch_quote_with_deadline", fetch), \
                mock.patch.object(self.module, "load_cache_unlocked", wraps=self.module.load_cache_unlocked) as reads, \
                mock.patch.object(self.module, "save_cache_unlocked", wraps=self.module.save_cache_unlocked) as writes:
            code, printed = self.run_main("--json", *symbols, "S0")
        self.assertIsNone(code)
        self.assertEqual([entry["symbol"] for entry in printed], symbols + ["S0"])
        self.assertTrue(all(entry["success"] for entry in printed))
        self.assertEqual(fetch.call_count, 12)
        self.assertEqual((reads.call_count, writes.call_count), (2, 1))
        self.assertEqual(set(self.stored()), {"OLD", *symbols})

    def test_a_refresh_served_from_the_cache_writes_nothing(self):
        self.module.update_cache({"AAPL": self.quote("AAPL", price=42.0)})
        with mock.patch.object(self.module, "fetch_batch") as batch, \
                mock.patch.object(self.module, "save_cache_unlocked") as writes:
            code, printed = self.run_main("--json", "AAPL")
        self.assertIsNone(code)
        self.assertEqual(printed[0]["quote"]["price"], 42.0)
        batch.assert_not_called()
        writes.assert_not_called()

    def test_each_quote_says_when_it_was_fetched(self):
        import time
        fetched_earlier = time.time() - 100
        with open(self.cache_path, "w") as cache_file:
            json.dump({"AAPL": {"timestamp": fetched_earlier, "result": self.quote("AAPL", price=42.0)}}, cache_file)

        before = time.time()
        with mock.patch.object(self.module, "fetch_batch", return_value={"MSFT": self.quote("MSFT", price=7.0)}):
            code, printed = self.run_main("--json", "AAPL", "MSFT")
        after = time.time()
        self.assertIsNone(code)
        cached, fresh = (entry["quote"] for entry in printed)
        # The app reads this key; a cached quote keeps the time it was first fetched.
        self.assertEqual(cached["fetchedAt"], fetched_earlier)
        self.assertTrue(before <= fresh["fetchedAt"] <= after)
        # The app reads the previous close's session date from both.
        self.assertEqual((cached["previousCloseDate"], fresh["previousCloseDate"]), ("2027-01-14", "2027-01-14"))
        # The cache stores the same time, so reading MSFT back later reports it unchanged.
        stored = self.stored()["MSFT"]
        self.assertEqual(stored["timestamp"], fresh["fetchedAt"])
        self.assertNotIn("fetchedAt", stored["result"])
        self.assertEqual(self.module.get_cached_quotes(["MSFT"])[0]["MSFT"]["fetchedAt"], fresh["fetchedAt"])

    def test_an_unusable_fresh_entry_is_refetched_and_dropped(self):
        import time
        with open(self.cache_path, "w") as cache_file:
            json.dump({
                # A previous close is present, so reading them needs no backfill.
                "BAD": {"timestamp": time.time(), "result": {"symbol": "BAD", "price": None, "previousClose": 4.0}},
                "GONE": {"timestamp": time.time(), "result": {"symbol": "GONE", "price": None, "previousClose": 4.0}},
            }, cache_file)
        fetched = {"BAD": self.quote("BAD", price=5.0), "GONE": None}
        with mock.patch.object(self.module, "fetch_batch", return_value=fetched) as batch:
            code, printed = self.run_main("--json", "BAD", "GONE")
        self.assertIsNone(code)
        batch.assert_called_once_with(["BAD", "GONE"], time_budget_seconds=None)
        self.assertEqual([entry["success"] for entry in printed], [True, False])
        stored = self.stored()
        self.assertEqual(set(stored), {"BAD"})
        self.assertEqual(stored["BAD"]["result"]["price"], 5.0)

    def test_single_symbol_text_mode_and_its_no_data_error(self):
        with mock.patch.object(self.module, "fetch_batch", return_value={"AAPL": self.quote("AAPL")}):
            code, printed = self.run_main("AAPL")
        self.assertIsNone(code)
        self.assertIn("AAPL @ ", printed)
        self.assertIn("Close: 10.00, PrevClose: 9.00", printed)

        # AAPL is now cached, so the failure uses a symbol that is not.
        with mock.patch.object(self.module, "fetch_batch", return_value={"MSFT": None}), \
                mock.patch.object(self.module, "fetch_single", return_value=None):
            code, printed = self.run_main("MSFT")
        self.assertEqual((printed["error_code"], printed["symbol"]), ("NO_DATA", "MSFT"))

    def test_key_check_reports_success_failure_and_unknown_services(self):
        with mock.patch.object(self.module, "fetch_real_time_quote_fmp", return_value=self.quote("AAPL")):
            code, printed = self.run_main("--test-key", "FMP")
        self.assertEqual((code, printed["success"]), (0, True))

        with mock.patch.object(self.module, "fetch_real_time_quote_fmp", return_value=None):
            code, printed = self.run_main("--test-key", "fmp")
        self.assertEqual((code, printed["success"]), (0, False))

        with mock.patch.object(self.module, "fetch_historical_data_twelvedata", return_value=[{"price": 1.0}]):
            code, printed = self.run_main("--test-key", "twelvedata")
        self.assertEqual((code, printed["success"]), (0, True))

        with mock.patch.object(self.module, "fetch_real_time_quote_fmp", side_effect=RuntimeError("boom")):
            code, printed = self.run_main("--test-key", "fmp")
        self.assertEqual((code, printed["success"]), (0, False))
        self.assertIn("boom", printed["message"])

        code, printed = self.run_main("--test-key", "other")
        self.assertEqual((code, printed["success"]), (0, False))
        self.assertIn("Unknown service", printed["message"])

    def test_errors_are_redacted_and_carry_the_optional_fields(self):
        import contextlib
        import io
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            self.module.output_error("RATE_LIMIT", "failed url=https://x.invalid/q?apikey=abc123secret", symbol="AAPL", retry_after=60)
        printed = json.loads(output.getvalue())
        self.assertNotIn("abc123secret", printed["message"])
        self.assertEqual((printed["error"], printed["symbol"], printed["retry_after"]), (True, "AAPL", 60))

    def test_non_finite_numbers_never_reach_the_output(self):
        value = {"a": float("nan"), "b": [float("inf"), 1.5], "c": (2.0,)}
        self.assertEqual(self.module.make_json_safe(value), {"a": None, "b": [None, 1.5], "c": [2.0]})



class PremarketFallbackTests(unittest.TestCase):
    # Good test: guards the fix for a pre-market bar shown with the wrong time and baseline (2026-12-12).
    def test_intraday_premarket_fallback_keeps_bar_time_and_friday_baseline(self):
        from datetime import date, datetime as real_datetime
        from zoneinfo import ZoneInfo

        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        module = load_module(os.path.join(root.name, "cache.json"))
        market_tz = ZoneInfo("America/New_York")
        now = real_datetime(2026, 12, 7, 8, 45, tzinfo=market_tz)
        bar_time = real_datetime(2026, 12, 7, 8, 20, tzinfo=market_tz)
        daily = _DailyFrame([
            (date(2026, 12, 3), 98.0),
            (date(2026, 12, 4), 100.0),
        ], tz=market_tz)
        intraday = _IntradayFrame(bar_time, 102.0)

        class FixedDateTime(real_datetime):
            @classmethod
            def now(cls, tz=None):
                return now.astimezone(tz) if tz is not None else now.replace(tzinfo=None)

        ticker = mock.Mock()
        ticker.info = {
            "currency": "USD",
            "quoteType": "EQUITY",
            "exchangeTimezoneName": "America/New_York",
        }
        ticker.fast_info = {}
        ticker.history.side_effect = lambda period, interval, **_kwargs: (
            daily if interval == "1d" else intraday
        )
        yahoo = mock.Mock()
        yahoo.Ticker.return_value = ticker

        with mock.patch.object(module, "YFINANCE_AVAILABLE", True), \
                mock.patch.object(module, "yf", yahoo, create=True), \
                mock.patch.object(module, "datetime", FixedDateTime), \
                mock.patch.object(module.time, "time", return_value=now.timestamp()):
            quote = module.fetch_real_time_quote_yfinance("AAPL")
            regular_time = int(real_datetime(2026, 12, 4, 16, tzinfo=market_tz).timestamp())
            ticker.info.update(regularMarketPrice=100.0, regularMarketTime=regular_time)
            quote_with_regular = module.fetch_real_time_quote_yfinance("AAPL")

        self.assertEqual(quote["marketState"], "PRE")
        self.assertEqual(quote["price"], 102.0)
        self.assertEqual(quote["previousClose"], 100.0)
        self.assertEqual(quote["previousCloseDate"], "2026-12-04")
        self.assertEqual(quote["timestamp"], int(bar_time.timestamp()))
        self.assertEqual(quote["preMarketPrice"], 102.0)
        self.assertEqual(quote["preMarketTime"], int(bar_time.timestamp()))
        self.assertEqual(quote["regularMarketPrice"], 100.0)
        self.assertIsNone(quote["regularMarketTime"])
        self.assertEqual(quote_with_regular["preMarketPrice"], 102.0)
        self.assertEqual(quote_with_regular["preMarketTime"], int(bar_time.timestamp()))
        self.assertEqual(quote_with_regular["regularMarketPrice"], 100.0)
        self.assertEqual(quote_with_regular["regularMarketTime"], regular_time)

    # Good test: guards the fix for a failed pre-market lookup hiding a valid close (2026-12-12).
    def test_failed_or_unverified_premarket_lookup_cannot_override_a_regular_close(self):
        from datetime import date, datetime, timedelta
        from zoneinfo import ZoneInfo

        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        module = load_module(os.path.join(root.name, "cache.json"))
        zone = ZoneInfo("America/New_York")
        now = datetime(2026, 12, 7, 8, 45, tzinfo=zone)
        friday = datetime(2026, 12, 4, 16, tzinfo=zone)
        daily = _DailyFrame([(date(2026, 12, 3), 98.0), (friday.date(), 100.0)], tz=zone)

        class Clock(datetime):
            @classmethod
            def now(cls, tz=None):
                return now.astimezone(tz)

        ticker = mock.Mock(info={"currency": "USD", "regularMarketPrice": 100.0,
                                "regularMarketTime": int(friday.timestamp())})
        yahoo = mock.Mock()
        yahoo.Ticker.return_value = ticker
        with mock.patch.object(module, "YFINANCE_AVAILABLE", True), \
                mock.patch.object(module, "yf", yahoo, create=True), \
                mock.patch.object(module, "datetime", Clock), mock.patch.object(module, "log_error"):
            for bad_bar in (RuntimeError("no history"), _IntradayFrame(None, 108),
                            _IntradayFrame(friday, 110), _IntradayFrame(now + timedelta(minutes=5), 111),
                            _IntradayFrame(now, float("nan"))):
                with self.subTest(bar=bad_bar):
                    ticker.history.side_effect = [daily, bad_bar]
                    quote = module.fetch_real_time_quote_yfinance("AAPL")
                    self.assertEqual((quote["price"], quote["regularMarketPrice"]), (100, 100))
                    self.assertEqual(quote["timestamp"], int(friday.timestamp()))
                    self.assertIsNone(quote["preMarketPrice"])
                    self.assertIsNone(quote["preMarketTime"])

            # With a verified pre-market observation there is no extra historical request.
            ticker.info.update(preMarketPrice=103, preMarketTime=int(now.timestamp()))
            ticker.history.reset_mock()
            ticker.history.side_effect = [daily]
            quote = module.fetch_real_time_quote_yfinance("AAPL")
            ticker.history.assert_called_once_with(period="5d", interval="1d", auto_adjust=False)
            self.assertEqual((quote["price"], quote["timestamp"]), (103, int(now.timestamp())))

    def test_premarket_timestamp_rejects_prior_day_overnight_and_future_bars(self):
        from datetime import datetime
        from zoneinfo import ZoneInfo

        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        module = load_module(os.path.join(root.name, "cache.json"))
        zone = ZoneInfo("America/New_York")
        now = datetime(2026, 12, 7, 8, 45, tzinfo=zone)
        candidates = (
            datetime(2026, 12, 4, 8, 20, tzinfo=zone),
            datetime(2026, 12, 7, 3, 55, tzinfo=zone),
            datetime(2026, 12, 7, 8, 50, tzinfo=zone),
            datetime(2026, 12, 7, 9, 30, tzinfo=zone),
        )
        for candidate in candidates:
            with self.subTest(candidate=candidate):
                self.assertIsNone(
                    module.premarket_observation_time(candidate.timestamp(), "AAPL", now)
                )


class OvernightBridgeTests(unittest.TestCase):
    def setUp(self):
        from datetime import date, datetime
        from zoneinfo import ZoneInfo

        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.module = load_module(os.path.join(root.name, "cache.json"))
        self.now = datetime(2026, 12, 6, 21, 7, tzinfo=ZoneInfo("America/New_York"))
        self.observed = int(self.now.timestamp()) - 120
        self.regular = int(datetime(2026, 12, 4, 16, tzinfo=self.now.tzinfo).timestamp())
        self.info = dict(regularMarketPrice=100, regularMarketTime=self.regular, currency="USD",
                         overnightMarketPrice=102, overnightMarketTime=self.observed,
                         quoteType="EQUITY", exchangeTimezoneName="America/New_York", marketState="OVERNIGHT")
        self.rows = [(date(2026, 12, 3), 98), (date(2026, 12, 4), 100)]

    def fetch(self, symbol="AAPL"):
        from datetime import datetime
        fixed = self.now

        class Clock(datetime):
            @classmethod
            def now(cls, tz=None):
                return fixed.astimezone(tz)

        ticker = mock.Mock(info=self.info)
        ticker.history.return_value = _DailyFrame(self.rows)
        yahoo = mock.Mock()
        yahoo.Ticker.return_value = ticker
        with mock.patch.object(self.module, "YFINANCE_AVAILABLE", True), \
                mock.patch.object(self.module, "yf", yahoo, create=True), \
                mock.patch.object(self.module, "datetime", Clock):
            result = self.module.fetch_real_time_quote_yfinance(symbol)
        ticker.history.assert_called_once_with(period="5d", interval="1d", auto_adjust=False)
        return result

    # Good test: guards the fix for historical London closes left in pence (2026-12-13).
    def test_twelve_history_normalizes_before_deriving_previous_close(self):
        m = self.module
        m.TWELVE_DATA_API_KEY = "mock"
        m.SYMBOL_ALIASES["MYUK"] = "REAL.L"
        m.get_fetch_priority = lambda _: ["twelvedata"]
        for currency, expected in (("GBp", 2.5), ("GBX", 2.5), (None, 2.5), ("GBP", 250)):
            m.twelvedata_request = lambda *_: dict(meta={"currency": currency}, values=[
                dict(datetime="2026-12-03", close="240"), dict(datetime="2026-12-04", close="250")])
            for symbol in ("MYUK", "REAL.L"):
                rows = m.fetch_historical_data(symbol, "2026-12-03", "2026-12-04")
                self.assertEqual(rows[-1]["symbol"], symbol)
                self.assertAlmostEqual(rows[0]["price"], expected * 0.96)
                self.assertEqual(rows[-1]["price"], expected)
                self.assertAlmostEqual(rows[-1]["previousClose"], expected * 0.96)

    # Good test: guards the fix for the wrong market clock for an aliased ticker (2026-12-13).
    def test_resolved_listing_controls_fallback_and_cache_sessions(self):
        from datetime import datetime
        m = self.module
        m.SYMBOL_ALIASES.update({"MYUS.L": "AAPL", "MYUK": "REAL.L"})
        m.TWELVE_DATA_API_KEY = "mock"
        m.make_fmp_request = lambda *_: [dict(price=102, previousClose=100, timestamp=self.observed)]
        m.twelvedata_request = lambda *_: dict(close=102, previous_close=100, timestamp=self.observed)
        fixed = self.now

        class Clock(datetime):
            @classmethod
            def now(cls, tz=None):
                return fixed.astimezone(tz)

        with mock.patch.object(m, "datetime", Clock):
            for fetch in (m.fetch_real_time_quote_fmp, m.fetch_real_time_quote_twelvedata):
                self.assertIsNone(fetch("MYUS.L"))
                self.assertEqual(fetch("MYUK")["symbol"], "MYUK")
        for day, hour, minute, schedule in ((6, 21, 0, None), (7, 3, 55, "us-0355"), (7, 4, 0, "us-0400")):
            boundary = fixed.replace(day=day, hour=hour, minute=minute).timestamp()
            quotes = {sym: dict(symbol=sym, price=101, previousClose=100, timestamp=self.regular)
                      for sym in ("MYUS.L", "MYUK")}
            if schedule:
                quotes["MYUS.L"]["overnight"] = dict(schedule=schedule, tradeDate="2026-12-07")
            m.update_cache(quotes, fetched_at=boundary - 5)
            with mock.patch.object(m.time, "time", return_value=boundary):
                cached = m.get_cached_quotes(quotes)[0]
                self.assertEqual(set(cached), {"MYUK"})
                self.assertEqual(cached["MYUK"]["providerSymbol"], "REAL.L")
                self.assertEqual(cached["MYUK"]["symbol"], "MYUK")
                with mock.patch.dict(m.SYMBOL_ALIASES, {"MYUK": "OTHER.L"}):
                    self.assertFalse(m.get_cached_quotes(["MYUK"])[0])

    def test_alias_previous_close_cache_uses_exchange_date(self):
        from datetime import datetime
        m = self.module
        m.SYMBOL_ALIASES.update({"MYUS.L": "AAPL", "MYUK": "REAL.L"})
        fixed = self.now

        class Clock(datetime):
            @classmethod
            def now(cls, tz=None):
                return fixed.astimezone(tz)

        with mock.patch.object(m, "datetime", Clock):
            for symbol in ("MYUS.L", "MYUK"):
                m.set_cached_prev_close(symbol, 98)
                self.assertEqual(m.get_cached_prev_close(symbol), 98)
            entries = m.load_cache_unlocked()[m.PREV_CLOSE_CACHE_KEY]
            self.assertEqual(entries["MYUS.L"]["date"], "2026-12-06")
            self.assertEqual(entries["MYUK"]["date"], "2026-12-07")

    def test_previous_close_keeps_legacy_xc_scaling_only_for_uk_listings(self):
        m = self.module
        m.SYMBOL_ALIASES["MYUS.XC"] = "AAPL"
        with mock.patch.object(m, "get_cached_prev_close", return_value=98), \
                mock.patch.object(m, "fetch_previous_close_from_history", return_value=9900) as history, \
                mock.patch.object(m, "set_cached_prev_close"):
            self.assertEqual(m.apply_previous_close_backfill("VOD.XC", {"price": 100})["previousClose"], 99)
            self.assertEqual(m.apply_previous_close_backfill("MYUS.XC", {"price": 100})["previousClose"], 98)
            history.assert_called_once_with("VOD.XC")

    # Good test: guards the fix for a stale after-hours price replacing the close (2026-12-13).
    def test_london_post_observations_follow_half_days_and_holidays(self):
        from datetime import datetime
        from zoneinfo import ZoneInfo
        self.module.SYMBOL_ALIASES["MYUK"] = "REAL.L"
        self.now = datetime(2026, 12, 24, 12, 35, tzinfo=ZoneInfo("Europe/London"))
        close = int(self.now.replace(minute=30).timestamp())
        self.info = dict(regularMarketPrice=102, regularMarketTime=close, currency="GBP",
                         marketState="POST", postMarketPrice=96, postMarketTime=close + 240)
        self.assertEqual(self.fetch("MYUK")["price"], 96)
        self.now = self.now.replace(hour=13, minute=30)
        self.assertIsNone(self.fetch("MYUK")["postMarketPrice"])
        self.now = self.now.replace(day=25, hour=16, minute=35)
        self.info["postMarketTime"] = int(self.now.timestamp()) - 60
        self.assertIsNone(self.fetch("MYUK")["postMarketPrice"])

    def test_cache_rejects_retained_post_and_expires_at_early_session_end(self):
        m = self.module
        m.SYMBOL_ALIASES["MYUS.L"] = "AAPL"
        end = int(self.now.replace(day=24, hour=17, minute=0).timestamp())
        quote = dict(symbol="MYUS.L", marketState="POST", price=96, regularMarketPrice=102,
                     regularMarketTime=end - 14400, previousClose=100, postMarketPrice=96)
        for stamp in (self.regular, end - 10):
            quote.update(timestamp=stamp, postMarketTime=stamp)
            m.update_cache({"MYUS.L": quote}, fetched_at=end - 5)
            with mock.patch.object(m.time, "time", return_value=end - 1):
                self.assertEqual(bool(m.get_cached_quotes(["MYUS.L"])[0]), stamp == end - 10)
            with mock.patch.object(m.time, "time", return_value=end):
                self.assertFalse(m.get_cached_quotes(["MYUS.L"])[0])

    # Good test: guards the fix for a stale after-hours price replacing the close (2026-12-13).
    def test_post_requires_current_session_and_preserves_source_time(self):
        self.module.SYMBOL_ALIASES["MYUS.L"] = "AAPL"
        for day, hour in ((7, 16), (24, 13)):
            self.now = self.now.replace(day=day, hour=hour, minute=5)
            close = int(self.now.replace(minute=0).timestamp())
            self.info = dict(regularMarketPrice=102, regularMarketTime=close, currency="USD",
                             marketState="POST", postMarketPrice=96)
            for stamp in (self.regular + 300, None, close - 60, close, close + 600, close + 240):
                self.info["postMarketTime"] = stamp
                q = self.fetch("MYUS.L")
                valid = stamp == close + 240
                self.assertEqual(q["price"], 96 if valid else 102)
                self.assertEqual(q["timestamp"], stamp if valid else close)
                self.assertEqual(q["postMarketTime"], stamp if valid else None)
                self.assertEqual(q["postMarketPrice"], 96 if valid else None)
            self.now = self.now.replace(hour=hour + 4, minute=0)
            self.assertIsNone(self.fetch()["postMarketPrice"])
        self.now = self.now.replace(day=25, hour=16, minute=5)
        self.info["postMarketTime"] = self.now.timestamp() - 60
        self.assertIsNone(self.fetch()["postMarketPrice"])

    def test_sunday_observation_is_separate_from_friday_day_return_including_cache(self):
        q = self.fetch()
        self.assertEqual((q["regularMarketPrice"], q["previousClose"], q["timestamp"]), (100, 98, self.regular))
        self.assertEqual(q["price"], 102)
        session = q["overnight"]
        self.assertEqual((q["marketState"], session["tradeDate"]), ("OVERNIGHT", "2026-12-07"))
        self.assertEqual(session["quote"]["timestamp"], "2026-12-07T02:05:00+00:00")
        self.assertEqual((session["quote"]["price"], session["quote"]["closeDate"]), (102, "2026-12-04"))
        self.assertAlmostEqual(session["quote"]["changePct"], 2)
        with mock.patch.object(self.module.time, "time", return_value=self.now.timestamp()):
            self.module.update_cache({"AAPL": q})
            cached = self.module.get_cached_quotes(["AAPL"])[0]["AAPL"]
        self.assertEqual(cached["overnight"], session)
        self.assertNotEqual(cached["fetchedAt"], self.observed)
        from datetime import timedelta
        # A cache entry may still be inside its TTL when Nasdaq closes.
        cutoff = self.now.replace(day=7, hour=3, minute=55)
        with mock.patch.object(self.module.time, "time", return_value=cutoff.timestamp()):
            self.module.update_cache({"AAPL": q}, fetched_at=(cutoff - timedelta(seconds=10)).timestamp())
            self.assertEqual(self.module.get_cached_quotes(["AAPL"])[0], {})

    def test_no_quote_from_a_flag_fetch_time_future_stamp_or_other_session(self):
        for price, stamp in [(None, self.observed), (0, self.observed), (True, self.observed), (102, None),
                             (102, self.regular), (102, self.now.timestamp() + 10)]:
            with self.subTest(price=price, stamp=stamp):
                self.info.update(overnightMarketPrice=price, overnightMarketTime=stamp)
                result = self.fetch()
                self.assertIsNone(result["overnight"]["quote"])
                self.assertEqual(result["price"], 100)
                self.assertNotEqual(result["marketState"], "OVERNIGHT")
        self.assertIsNone(self.fetch("VOD.L")["overnight"])

    # Good test: caught this: the pre-market time was dropped from a quote (2026-12-12).
    def test_regular_timestamp_and_pre_post_timestamps_are_never_replaced_with_fetch_time(self):
        self.info.pop("regularMarketTime")
        self.info.update(preMarketTime=self.regular - 3600, postMarketTime=self.regular + 3600)
        q = self.fetch()
        self.assertIsNone(q["regularMarketTime"])
        self.assertEqual(q["preMarketTime"], self.regular - 3600)
        self.assertIsNone(q["postMarketTime"])
        self.assertEqual(q["overnight"]["quote"]["timestamp"], "2026-12-07T02:05:00+00:00")

    def test_fallback_providers_cannot_use_an_untimed_or_overnight_price_as_regular(self):
        for stamp, expected in [(None, False), (self.observed, False), (self.regular, True)]:
            self.assertEqual(self.module.usable_generic_quote_time("AAPL", stamp, self.now), expected)
        self.assertTrue(self.module.usable_generic_quote_time("VOD.L", None, self.now))

    def test_unverified_split_basis_keeps_the_observation_without_a_comparison(self):
        for price, pct in [(50.5, None), (125.01, None), (75, -25), (125, 25)]:
            with self.subTest(price=price):
                self.info["overnightMarketPrice"] = price
                result = self.fetch()
                quote = result["overnight"]["quote"]
                self.assertEqual((quote["price"], result["price"]), (price, price))
                self.assertEqual(quote["timestamp"], "2026-12-07T02:05:00+00:00")
                self.assertEqual(quote["changePct"], pct)
                self.assertEqual(quote["closeDate"], "2026-12-04" if pct is not None else None)
                self.assertEqual((result["regularMarketPrice"], result["previousClose"]), (100, 98))

        self.info["overnightMarketPrice"] = 50.5
        old = self.fetch()
        old["overnight"]["quote"].update(changePct=-49.5, closeDate="2026-12-04")
        with mock.patch.object(self.module.time, "time", return_value=self.now.timestamp()):
            self.module.update_cache({"AAPL": old})
            cached = self.module.get_cached_quotes(["AAPL"])[0]["AAPL"]["overnight"]["quote"]
        self.assertEqual(cached["price"], 50.5)
        self.assertEqual(cached["timestamp"], "2026-12-07T02:05:00+00:00")
        self.assertIsNone(cached["changePct"])

    def test_partial_monday_bar_does_not_become_friday_price_or_one_day_baseline(self):
        self.now = self.now.replace(day=7, hour=2)
        self.rows.append((self.now.date(), 105))
        self.info.pop("regularMarketPrice")
        q = self.fetch()
        self.assertEqual((q["regularMarketPrice"], q["previousClose"], q["price"]), (100, 98, 102))
        self.assertIsNone(q["regularMarketTime"])

    def test_previous_close_carries_the_exchange_date_of_its_daily_bar(self):
        from datetime import date, datetime
        from zoneinfo import ZoneInfo

        # Sunday night in New York: Friday's regular price against Thursday's close.
        self.assertEqual(self.fetch()["previousCloseDate"], "2026-12-03")
        london = ZoneInfo("Europe/London")
        self.info = dict(regularMarketPrice=105, currency="GBP", quoteType="EQUITY",
                         exchangeTimezoneName="Europe/London", marketState="REGULAR")
        self.rows = [(date(2026, 12, 3), 98), (date(2026, 12, 4), 100), (date(2026, 12, 7), 105)]
        self.now = datetime(2026, 12, 7, 10, 0, tzinfo=london)
        self.info["regularMarketTime"] = int(self.now.timestamp()) - 60
        q = self.fetch("FAKE.L")
        self.assertEqual((q["previousClose"], q["previousCloseDate"]), (100, "2026-12-04"))
        # Before Monday's open the regular price is Friday's close, measured from Thursday's.
        self.rows.pop()
        self.now = datetime(2026, 12, 7, 7, 0, tzinfo=london)
        self.info.update(marketState="CLOSED", regularMarketPrice=100,
                         regularMarketTime=int(datetime(2026, 12, 4, 16, 35, tzinfo=london).timestamp()))
        q = self.fetch("FAKE.L")
        self.assertEqual((q["previousClose"], q["previousCloseDate"]), (98, "2026-12-03"))
        # A close from the history fallback has no session date.
        quote = {"symbol": "FAKE.L", "price": 105, "previousClose": None, "previousCloseDate": "2026-12-04",
                 "currency": "GBP"}
        with mock.patch.object(self.module, "get_cached_prev_close", return_value=None), \
                mock.patch.object(self.module, "fetch_previous_close_from_history", return_value=101.0), \
                mock.patch.object(self.module, "set_cached_prev_close"):
            filled = self.module.apply_previous_close_backfill("FAKE.L", quote)
        self.assertEqual((filled["previousClose"], filled["previousCloseDate"]), (101.0, None))
        quote = {"symbol": "FAKE.L", "price": 105, "previousClose": None, "previousCloseDate": "2026-12-04"}
        with mock.patch.object(self.module, "get_cached_prev_close", return_value=99.0):
            self.assertIsNone(self.module.apply_previous_close_backfill("FAKE.L", quote)["previousCloseDate"])

    def test_no_overnight_reference_from_an_older_close(self):
        self.rows.pop()
        q = self.fetch()["overnight"]["quote"]
        self.assertEqual(q["price"], 102)
        self.assertIsNone(q["closeDate"])
        self.assertIsNone(q["changePct"])

    def test_cutoffs_holidays_maintenance_and_shortened_regular_session(self):
        from datetime import datetime
        def local(value):
            return datetime.fromisoformat(value).replace(tzinfo=self.now.tzinfo)
        for clock, schedule, expected in [
                ("2026-12-06T20:59", "us-0400", None), ("2026-12-05T21:05", "us-0400", None),
                ("2026-12-07T03:54", "us-0355", "2026-12-07"), ("2026-12-07T03:55", "us-0355", None),
                ("2026-12-07T03:59", "us-0400", "2026-12-07"), ("2026-12-07T04:00", "us-0400", None),
                ("2026-12-24T21:05", "us-0355", None), ("2026-12-31T21:05", "us-0400", None),
                ("2027-01-18T21:05", "us-0400", "2027-01-19")]:
            day = self.module.overnight_trade_date(local(clock), schedule)
            self.assertEqual(day.isoformat() if day else None, expected, clock)
        self.assertEqual(self.module.clock_market_state("AAPL", local("2026-12-24T13:05")), "POST")
        self.assertEqual(self.module.clock_market_state("AAPL", local("2026-12-24T17:05")), "CLOSED")


if __name__ == "__main__":
    unittest.main()
