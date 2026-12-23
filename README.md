<div align="center">

<img src="Stockbar/Assets.xcassets/Ribbon.appiconset/Ribbon-256.png" alt="Stockbar’s blue and cyan ribbon S" width="128" height="128">

# StockBar

**Your portfolio, live in the macOS menu bar.**

Holdings, gains, dividends, earnings dates, charts, alerts and analytics in a native Mac app, with manual portfolios, Trading 212 and Folync.

[![Latest release](https://img.shields.io/github/v/release/jayjay181818/StockBar?label=release&color=2ea44f)](https://github.com/jayjay181818/StockBar/releases/latest)
![macOS 15.4+](https://img.shields.io/badge/macOS-15.4%2B-000000?logo=apple&logoColor=white)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)
![Python 3.13](https://img.shields.io/badge/Python-3.13-3776AB?logo=python&logoColor=white)
![SwiftUI + AppKit](https://img.shields.io/badge/UI-SwiftUI%20%2B%20AppKit-0A84FF)

[Quick start](#-quick-start) · [Features](#-features) · [User guide](Docs/UserGuide.md) · [FAQ](Docs/FAQ.md) · [Wiki](https://github.com/jayjay181818/StockBar/wiki) · [Releases](https://github.com/jayjay181818/StockBar/releases)

</div>

<p align="center">
  <img src="Docs/images/overview.png" alt="Stockbar's Overview in dark mode: the sidebar, the total value with today's change, the day's portfolio chart, a summary, and the selected position" width="900">
  <br>
  <sub>Overview in Stockbar 3.9.1.</sub>
</p>

## ✨ Highlights

|  |  |
|---|---|
| 📈 **Menu bar first** | Portfolio total and per-stock items in the menu bar, each with a chart popover. The portfolio popover shows movers for the selected period and upcoming events. |
| 🗂️ **One window for everything** | Overview, Holdings, Activity, Alerts, Charts, Income, Calendar, Trades, Risk, Allocation, Data Health, Backups, Diagnostics and Settings in one see-through window with a floating sidebar. |
| 💷 **Income and dates** | Dividends expected and received, and a calendar of dividend and earnings dates. |
| 🏦 **Bring your own source** | Manual holdings and watchlists, or read-only Trading 212 broker sync. Stockbar can also read a self-hosted Folync portfolio, a private project not yet released to the public. |
| 🌍 **Multi-currency** | USD, GBP, EUR, JPY, CAD and AUD totals, with UK pence (GBX) handled once and correctly. |
| 🔔 **Alerts** | Price above or below a level, or a percentage move, delivered as macOS notifications. |
| ⏰ **Reminders** | Optional notifications on the weekday before a holding goes ex-dividend or reports earnings, and when a dividend is paid, from the Calendar's dates. |
| 🧮 **Analytics** | Value at risk, Sharpe and Sortino, drawdowns, correlation, sector allocation and attribution. |
| 🐍 **Sets itself up** | Stockbar installs its own Python for market data. Nothing needs installing first. |
| 🔄 **Updates itself** | Stable, Testing and Experimental channels, straight from GitHub releases. Every update is signature-checked. |
| 🔒 **Private by design** | Data stays on your Mac, credentials stay in the Keychain, and logs are redacted. |

## 📸 Screenshots

<p align="center">
  <img src="Docs/images/menubar-items.png" alt="Two Stockbar items in the menu bar: a stock with its price and today's change, and the portfolio total with today's change" width="344">
  <br><sub>A stock item and the portfolio item in the menu bar</sub>
</p>

<table>
  <tr>
    <td width="32%" align="center" valign="top">
      <img src="Docs/images/portfolio-popover.png" alt="The portfolio popover from the menu bar: total value and today's change, the day's chart with a dotted Last close line, Today, 1 week and 1 month buttons, today's movers as bars, total return and cost basis" width="260">
      <br><sub>The portfolio popover</sub>
      <br><br>
      <img src="Docs/images/stock-popover.png" alt="A stock's popover: its price and today's change, a 24-hour chart against the S&P 500, market value, total P&L, 1D P&L, and units with average cost" width="260">
      <br><sub>A stock's popover</sub>
    </td>
    <td align="center" valign="top">
      <img src="Docs/images/holdings.png" alt="Holdings: net value, total gains and tracked symbols, then a table of each holding's price, value, weight, today's change, total gain and menu bar switch" width="560">
      <br><sub>Holdings</sub>
      <br><br>
      <img src="Docs/images/charts.png" alt="Charts: the portfolio value over one day, with performance metrics below" width="560">
      <br><sub>Charts</sub>
    </td>
  </tr>
  <tr>
    <td colspan="2" align="center">
      <img src="Docs/images/allocation.png" alt="Allocation: sector allocation as a ring chart with each sector's value, share and day change, a diversification score, and how the holdings move together" width="440">
      <img src="Docs/images/risk.png" alt="Risk: volatility, Sharpe and Sortino ratios, the worst fall, a chart of how far below its peak the portfolio has been, value at risk and falls of more than 5%" width="440">
      <br><sub>Allocation and Risk</sub>
    </td>
  </tr>
</table>

## 🚀 Quick start

**Requirements:** macOS 15.4 or later.

1. Download `Stockbar-<version>.zip` from the [latest release](https://github.com/jayjay181818/StockBar/releases/latest) and unzip it. Version 3.6.0 and earlier have no download; testing and experimental builds are on the [Releases page](https://github.com/jayjay181818/StockBar/releases), marked *Pre-release*.
2. Move **Stockbar** to your Applications folder **before** opening it. Until it is moved, macOS runs a downloaded app from a read-only copy, where it cannot update itself.
3. Open it. macOS refuses the first time, because the app is not notarised by Apple: open **System Settings → Privacy & Security**, scroll down to **Security** and choose **Open Anyway**. This is needed once per Mac.

From then on Stockbar updates itself: see [Updates](#-updates).

<details>
<summary><b>Build from source instead</b></summary>

Needs a current Xcode.

```bash
git clone https://github.com/jayjay181818/StockBar.git
cd StockBar
bash script/develop.sh run      # build, sign and launch
```

Or open `Stockbar.xcodeproj` in Xcode and run the **Stockbar** scheme. Updates are off in these development builds.

</details>

On first launch, Stockbar asks to **Set Up Stockbar's Python**. Choose **Set Up Automatically**. It needs an internet connection and usually takes under a minute.

> [!NOTE]
> Setup uses `uv` or a Python 3.10+ if one is installed. Otherwise it downloads a pinned release of `uv`, refuses it unless its SHA-256 matches the value built into Stockbar, and keeps it and its Python in Stockbar's own Application Support folder. You can also run it from the terminal with `bash script/setup_python_env.sh`, or do it later from **Settings → Advanced → Python**.

Then open **Holdings → Edit → Add Holding** and enter symbols in Yahoo Finance format (`AAPL`, `VOD.L`, `SHOP.TO`). The [User Guide](Docs/UserGuide.md) covers every screen.

> [!TIP]
> Upgrading from 2.x? Make a backup first (**Backups → Back Up Now**). The first 3.x launch migrates the store in place, and older backups still restore.

## 🔄 Updates

Stockbar looks for a new version about once a day and offers it with its release notes. **Settings → General → Updates** has the channel, the automatic check and **Check Now**; **Stockbar → Check for Updates…** does the same from the menu.

| Channel | What you get |
|---|---|
| **Stable** (default) | Released versions only. |
| **Testing** | Every change as it lands in the `testing` branch, before it is released, as well as released versions. May be rough. |
| **Experimental** | Builds of the `experimental` branch, which is used only for major changes, such as an overhaul of the app, or for temporary testing. Things may break, and it can go quiet for long periods. A release or a testing build arrives once that branch includes it. |

- Updates are downloaded from this repository's GitHub releases. Each one is checked against a signing key built into Stockbar before it is installed, and a download or update list that fails the check is refused.
- After every update macOS asks once for access to your saved credentials in the Keychain. Choose **Always Allow**. GitHub downloads use an ad hoc signature that changes with each build.
- Moving from Testing back to Stable keeps the build you have until a newer version is released.

## 🧭 Features

### 💼 Portfolio and holdings
- A see-through window with a grouped sidebar in a floating panel: **Portfolio** (Overview, Holdings, Activity, Alerts), **Analysis** (Charts, Income, Calendar, Trades, Risk, Allocation) and **System** (Data Health, Backups, Diagnostics, Settings). The footer shows the portfolio source, the last update and a Refresh button. Reduce Transparency, or **Glass effects** turned off in Settings → Appearance, makes the window solid.
- The Overview shows the total, today's and the period's change over 1D to All, and with Folync what the total is made of: net deposits, unrealised and realised gains, and income, interest and fees.
- The Holdings table has search, summary tiles, a Weight column and an Edit mode. The **Amounts / Percent** switch beside the search field shows **Today** and **Total gain** as amounts or percentages.
- Manual holdings, watchlist-only symbols and broker-linked holdings can coexist.

### 💷 Income, Calendar, Activity and Trades
- **Income:** with Folync, Folync's own dividend figures: expected, received and by holding. With a local or Trading 212 portfolio, an estimate from Yahoo's record of each holding's dividends, labelled as one.
- **Calendar:** dividend and earnings dates as a month grid and a list, for the year ahead and the year past, with past earnings per share as Yahoo gives them. Dividends are Folync's, or the Income estimate's; earnings dates are Yahoo's. **Next up** in the popover and on the Overview lists the next three dates within 14 days.
- **Activity** and **Trades** (Folync only): every transaction Folync holds, by month, and every position opened, with how it did.

### 📊 Menu bar
- The portfolio item shows total value and today's change, with a popover chart (Today, 1 week, 1 month), movers for that period and Next up. With Folync, the popover's total P&L is measured against net deposits by default, or against cost basis (Settings → General → Measure P&L Against).
- Per-stock items have their own display modes or a custom template (`{symbol} {price} {arrow}{changePct}`), plus a popover with an optional S&P 500 or FTSE 100 benchmark line. A US share shows its overnight price in both, marked **Overnight**.
- Stock items can be limited to times when an external display is connected.
- Stock items can follow a schedule: London shares, US shares and other listings each have one, and any holding can have its own. **Market hours** follows the exchange's calendar, so weekends, holidays and half days need no setting, with a chosen time before the open and after the close. US shares can follow pre-market and after-hours, and London and US shares can stay **around the clock** until 20:00 New York on Friday, the end of US after-hours (01:00 on Saturday in the UK for most of the year). **Custom times** sets days of the week and two clock times, which may run past midnight.

### 🏦 Trading 212 and Folync
- **Trading 212:** read-only API Key + Secret in the Keychain. Test Connection and Preview Import run before anything is linked. Auto-sync runs every 5 minutes by default. Trading is never supported or needed.
- **Folync:** a self-hosted, authoritative portfolio source, read-only in Stockbar: transactions are added and changed in Folync itself. Optional history, candles, benchmarks and FX, and the Income, Trades and Activity pages, each with its own switch. Local holdings are kept aside and restored when you switch back. Folync is a private project that hasn't been released to the public yet. Stockbar doesn't need it: manual holdings or a Trading 212 account, with market data from Yahoo Finance (and optionally FMP or Twelve Data), work on their own. Only the Activity and Trades pages need Folync.

### 📈 Market data and charts
- yfinance is the primary market-data provider. Financial Modeling Prep and Twelve Data are fallbacks.
- Interactive Swift Charts for portfolio value, gains and individual symbols, as line or candlestick charts with indicators and benchmark comparisons.

### 🛡️ Reliability
- Automatic daily backups, restore from any backup, and Data Health and Diagnostics screens.
- Password-protected export and import of settings, API keys and, optionally, the whole portfolio, for moving to another Mac.
- Atomic, ordered Core Data saves, retry and cooldown for failing symbols, and redacted logs.

<details>
<summary><b>📖 Full feature reference</b></summary>

#### Portfolio And Holdings
- Stockbar window with a grouped sidebar: Portfolio (Overview, Holdings, Activity, Alerts), Analysis (Charts, Income, Calendar, Trades, Risk, Allocation) and System (Data Health, Backups, Diagnostics, Settings). The sidebar footer shows the active portfolio source, the last update and a Refresh button. View → Hide Sidebar (⌃⌘S) gives the page the whole width.
- Holdings table with search, summary tiles and an Edit mode for visibility, symbol, units, average cost, currency and row actions, plus Price, Value, Weight, Today and Total gain columns.
- One Amounts / Percent switch sets both the Today and the Total gain columns, and is remembered.
- Net value, Total gains and Tracked symbols summary cards show currency symbols and thousands separators, with the USD equivalent on a second line when USD is not the primary display currency.
- Manual holdings, watchlist-only symbols, and broker-linked holdings can coexist.
- UK `.L` holdings and GBX/GBP cost bases are normalized consistently for display and gain calculations.

#### Trading 212 Broker Sync
- Trading 212 is off by default and can be enabled from Settings → Connections as a broker/portfolio provider.
- Credentials are API Key + API Secret and are stored in macOS Keychain only.
- Supports Live / Real Money and Demo / Paper (the default) environments with separated account keys and cache namespaces.
- Account type and label are configurable, including Stocks & Shares ISA (the default), Invest/general, and Unknown/custom. CFD accounts can be chosen but are not supported by Trading 212's API, so the actions are disabled.
- Read-only Test Connection and Preview Import flow before linking anything.
- Preview maps Trading 212 provider tickers to canonical instruments and audits manual matches, quantity deltas, and conflicts.
- Link Matched Holdings saves broker links only after user confirmation. Import Broker-Only Holdings adds clean positions you have not entered by hand.
- Sync Linked Holdings and Reconcile Holdings Now act at once. An hourly check that applies holding changes, and automatic import of new positions during it, are off by default.
- Linked Trading 212 holdings use broker-provided live position data by default for quantity, current price, value, average cost, and P/L.
- Auto-sync uses one bulk Trading 212 positions/account refresh every 5 minutes by default when enabled (selectable: 30 seconds, 1, 5, 15 or 30 minutes).
- Market-data providers are not called unnecessarily for linked Trading 212 holdings during normal broker sync.
- Optional setting can delete linked manual holdings when the position is removed from Trading 212.
- Trading/order execution is not supported and is never required.

#### Folync Portfolio Source
- Folync is a private project that hasn't been released to the public yet. Everything below applies only if you run a Folync server; without one, use manual holdings or Trading 212.
- Stockbar can use a self-hosted Folync instance as the authoritative read-only source for portfolio holdings, valuation, cash, P/L, freshness, and history.
- Enter the HTTPS Folync URL and dedicated client token. Choose **Test Connection**, select a portfolio or **All portfolios**, then choose **Preview** and **Save & Activate**. **Refresh Now** only checks the saved connection.
- Folync tokens are stored in macOS Keychain. Plain HTTP is accepted only for `localhost` and `127.0.0.1` development endpoints.
- Stockbar polls Folync conditionally every 60 seconds, keeps the last valid snapshot visible when Folync is offline, and surfaces stale, dirty, rebuilding, or unavailable states.
- Existing local holdings, Trading 212 credentials, broker links, history, and backups remain untouched and can be restored by switching back to the local portfolio.
- Folync-backed financial fields are read-only, and Stockbar changes nothing in Folync. Local watchlists, alerts, menu-bar visibility, and UI preferences remain owned by Stockbar.
- Folync's dividends, trade analysis and transactions feed the Income, Calendar, Trades and Activity pages. Each page asks Folync only when it is opened or refreshed, and each has its own switch under **What Stockbar reads from Folync**, on by default.
- The same section independently controls historical line charts, candlestick/OHLCV charts, benchmark market data, exchange rates, and whole-series legacy fallback.
- New connections enable only categories that Folync reports supported and ready. Existing Folync configurations migrate with every new category off and never become enabled merely because server readiness changes later.
- Each active series uses current Folync data, then the last valid Folync cache marked stale/partial, then one complete legacy-provider series only when fallback is enabled, otherwise an explicit unavailable state. Folync and legacy points are never spliced into one series.
- Stockbar-only watchlist symbols remain local. Folync-held assets, configured benchmarks, and Folync-allowlisted symbols may use Folync and display their own source, freshness, and coverage status.

#### Market Data And Charts
- yfinance remains the primary general market-data provider.
- Financial Modeling Prep and Twelve Data remain fallback providers for watchlists, manual holdings, historical data, and provider failures.
- The historical **Fetch order** is configurable from Settings → Connections; live quotes use a fixed provider order.
- Historical charts use the existing market-data system unless their independent Folync line-history or OHLCV route is enabled and usable.
- Interactive Swift Charts views cover portfolio value, portfolio gains, and individual symbol performance.
- Individual stock charts combine stored price snapshots with memory-only live samples. Same-day historical backfills are merged by timestamp, so earlier intraday points are kept even when the symbol already has a current-day sample.
- Benchmark support includes symbols such as `^GSPC` and `^FTSE`.
- Earnings dates and past earnings, and for a local or Trading 212 portfolio dividend dates and past dividends, come from Yahoo through the same Python helper. They are asked for only when Income or Calendar is opened or refreshed, and kept for a day.

#### Menu Bar Experience
- Portfolio total can be shown in the macOS menu bar with configurable formatting.
- Individual stock menu bar items can be shown or hidden.
- Stock dropdowns include current values, day/position changes, grouped currency-formatted P/L amounts, and lightweight chart surfaces with memory-only live samples, 2-minute `1D` display buckets, and the latest live endpoint.
- After a relaunch, if memory-only samples are sparse, stock dropdowns request missing 1D symbol and benchmark history, then refresh the open chart when the snapshots arrive.
- The portfolio dropdown `1D` reconstructs the current portfolio over the last 24 hours from current holdings plus available symbol snapshots/live samples, with missing symbol history fetched in the background when coverage is thin.
- Menu bar values update from Trading 212 broker sync for linked holdings, from Folync when it is the portfolio source, and from market-data refreshes for manual/watchlist symbols.
- Stock items can be limited to times when an external display is connected (Settings → Menu Bar → Menu Bar Visibility), and to the times their schedule allows (Settings → Menu Bar → Menu Bar Schedule, or the clock beside a holding's Menu Bar switch in Holdings).

#### Settings
- Embedded Settings section in the main Stockbar window with tabs: General, Menu Bar, Appearance, Connections, Refresh, and Advanced, each a set of cards at the page's full width.
- App menu Settings, `Cmd+,`, sidebar Settings, and menu popover Preferences all route to the embedded Settings section.
- Connections includes **Market-data keys** for FMP and Twelve Data (with Save & Test, Remove and each key's status), the Folync portfolio source, Trading 212 broker configuration, and the **Fetch order** of fallback providers.
- Trading 212 settings include enable/disable, environment, account type, account label, credential status, Test Connection, Preview Import, Link Matched Holdings, auto-sync settings, and missing-position deletion behavior.
- Sensitive credential fields stay empty after save by design; stored status is shown instead.
- Advanced → Memory has **Quit Python Helper When Idle** (on by default: the idle helper quits after about 90 seconds; off, it is kept for 15 minutes) and **Roll Digits When Figures Change** (on by default; off saves the 6 to 10 MB macOS keeps for the rolling digits).
- Advanced → **Earnings Figures** sets, per holding, the currency of the past EPS figures Calendar shows (Yahoo gives them without one), or hides them.

#### Reliability, Backups, And Diagnostics
- Backups view for creating, inspecting, and restoring portfolio backups.
- Settings → Advanced → Export & Import saves settings and API keys (**Settings & Keys**), or those plus the portfolio database (**Everything**), to one `.stockbarexport` file encrypted with AES-256-GCM under a password you choose. Import checks the whole file first, backs up the portfolio, rolls back on any failure, then offers to relaunch.
- Data Health and Diagnostics views for current portfolio/cache state and log review.
- Core Data persistence for trades, trading info, historical snapshots, and analytics data.
- Broker links are stored separately from market quote/historical caches.
- Broker positions use normalized account + provider ticker identity, so ticker or display-name changes do not create another holding. A versioned startup migration writes and validates a recovery bundle before repairing economically identical alias duplicates; mismatches remain unchanged and quarantined for review.
- Folync schema v2 supplies canonical, display/quote, alias, ISIN, asset, and portfolio identity. Stockbar prefers v2, falls back to v1 for older Folync servers, and keeps historical price series under their original symbols with alias-aware reads.
- Log redaction covers API keys, Trading 212 credentials, auth headers, and sensitive account identifiers.
- Memory pressure handling, cache maintenance, retry/cooldown behavior, and Python subprocess timeouts are built in.

</details>

## 🔌 Data sources

| Source | Provides | Credentials |
|---|---|---|
| **yfinance** (Yahoo Finance) | Quotes, history and OHLC; the primary provider. Dividend and earnings dates, and dividends for a local or Trading 212 portfolio's Income estimate | None |
| **Financial Modeling Prep**, **Twelve Data** | Fallback quotes and history | API key in the Keychain |
| **Trading 212** | Read-only linked broker positions, value and P/L | API Key + Secret in the Keychain |
| **Folync** (self-hosted; private, not yet public) | Authoritative portfolio, read-only; optional history, candles, benchmarks and FX; dividends, transactions and trade analysis | Client token in the Keychain |

Market-data providers run in Stockbar's own Python. Trading 212 and Folync work without it.

## 🔒 Privacy and security

- Portfolio data is stored locally (Core Data and Application Support). Market-data requests send ticker symbols (with an API key where the provider needs one) to the providers you configure. With a Folync portfolio, Calendar sends the holdings' ticker symbols to Yahoo for earnings dates, never amounts or units.
- GitHub downloads keep credentials local. [Personally signed copies](Docs/Development.md#personal-releases) can optionally [sync credentials through iCloud Keychain](Docs/UserGuide.md#connections-trading-212-and-folync). Personal copies can [check for signed updates through iCloud Drive](Docs/UserGuide.md#private-updates).
- Trading 212 and Folync credentials and the FMP and Twelve Data API keys live in the macOS Keychain. The Python helper is handed the two API keys through its environment for each run; keys an earlier version left in the settings file are moved to the Keychain the first time they are needed. Trading 212 and Folync credential fields stay empty after saving, and logs redact keys, tokens, auth headers and account identifiers.
- Trading 212 access is read-only. Stockbar never places orders, so don't enable *Orders - Execute*.
- The `uv` download Stockbar's Python setup uses is pinned and checked against a built-in SHA-256.
- Update checks fetch one file from GitHub and send nothing about you or your Mac beyond what any web request shows (your IP address and the Stockbar version). Updates are built by GitHub Actions from this repository, signed ad hoc, and verified with an EdDSA key before they are installed.

## 📚 Documentation

| Guide | What's inside |
|---|---|
| 🌐 [Wiki](https://github.com/jayjay181818/StockBar/wiki) | Pages by topic, written from these documents: installing, every screen, Trading 212 and Folync, settings, updates, backups, troubleshooting, and pages for developers |
| 📘 [User Guide](Docs/UserGuide.md) | Every screen, the menu bar, alerts, currencies, connections and shortcuts |
| ❓ [FAQ](Docs/FAQ.md) | Common questions and fixes |
| 🏗️ [Architecture](Docs/Architecture.md) | Components, data flow and source ownership |
| 🛠️ [Development](Docs/Development.md) | Tests, isolation, the acceptance harness, release builds and updates |
| 🧰 [Recovery scripts](Scripts/README.md) | Backup and restore from outside the app |
| 📝 [Changelogs](Changelogs/) | Detailed release notes for every version |

<details>
<summary><b>🏗️ Architecture overview</b></summary>

StockBar uses a hybrid Swift + Python architecture:

- **Swift/AppKit/SwiftUI**: Main app windows, settings, menu bar controllers, portfolio state, Trading 212 provider, broker sync, analytics, diagnostics, and persistence orchestration.
- **Core Data**: Portfolio trades, trading info, historical price snapshots, and portfolio snapshots.
- **Keychain**: Trading 212 credentials, the Folync client token and the FMP and Twelve Data API keys.
- **Python/yfinance subprocesses**: General market quotes, OHLC data, and historical data fetches when the corresponding Folync category is disabled, unavailable with fallback enabled, or the symbol is local-only.
- **MarketDataProvider path**: yfinance, FMP, and Twelve Data for quotes, watchlists, and history.
- **BrokerProvider path**: Trading 212 for broker-linked holdings and live position data.
- **Folync supplemental router**: Category-aware, ETag-backed cached history, benchmark, and USD-base FX reads with no writes to Core Data.

Broker data and market data are intentionally separate. Trading 212 is the source of truth for linked broker positions. Folync may replace a selected market-data category when enabled, while yfinance/FMP/Twelve Data continue to serve disabled categories, local-only watchlists, and explicit whole-series fallback.

</details>

<details>
<summary><b>🧑‍💻 Setup guides: manual portfolio, Trading 212 and Python</b></summary>

#### Python For Market Data
Recommended: give Stockbar its own environment with a current Python. It uses `uv` or Python 3.10+ if installed, otherwise downloads a pinned, checksum-verified `uv` for Stockbar's own use:

```bash
bash script/setup_python_env.sh
```

Stockbar picks it up automatically, and the app offers the same setup on first launch. Alternatively, install the pins into another Python 3.10+ and set `pythonInterpreterPath` to it (Apple's `/usr/bin/python3` 3.9 is not supported):

```bash
python3 -m pip install -r Stockbar/Resources/requirements.txt
```

#### Manual Portfolio Setup
1. Launch StockBar.
2. Open the main Stockbar window from the menu bar or app menu.
3. Go to Holdings.
4. Use Add Holding to add or edit manual positions.
5. Use Settings → Connections to configure market-data keys and the fetch order if needed.
6. Use the pages in the sidebar as needed. Activity and Trades need a Folync portfolio.

#### Trading 212 Setup
1. Open Settings → Connections.
2. Enable Trading 212.
3. Choose Live / Real Money or Demo / Paper.
4. Select the account type and account label, for example `Trading 212 ISA`.
5. Paste the Trading 212 API Key and API Secret, then save credentials to Keychain.
6. Use Test Connection.
7. Use Preview Import to review proposed mappings and conflicts.
8. If all rows are clean manual matches, use Link Matched Holdings.
9. Leave auto-sync on (the default) to refresh linked holdings from Trading 212 every 5 minutes.

Trading 212 setup is read-only until you explicitly link matched holdings. Previewing does not mutate holdings, backups, historical data, market caches, or Core Data trade rows.

</details>

<details>
<summary><b>📐 How values, charts and refreshes work</b></summary>

#### Holdings
- **Price** shows the latest display price for the position source.
- **Value** is current price multiplied by units.
- **Today** is Folync's own figure with a Folync portfolio, otherwise the change since the holding's last official close (see *What "today" means* in the [User Guide](Docs/UserGuide.md)).
- **Weight** is the holding's share of the portfolio: Folync's own figure with a Folync portfolio, otherwise the holding's value as a share of the net value.
- **Total gain** compares current price with normalized average cost.
- The Amounts / Percent switch sets both Today and Total gain. Clicking the Instrument, Price or Weight header sorts the table.
- Amount mode shows signed currency values with symbols and thousands separators, for example `+$12,345.67`.
- Summary cards show the primary currency first and add the USD equivalent on a second line when USD is not the selected display currency, for example `£10,000.00` over `$12,700.00 in US dollars`.
- Linked Trading 212 holdings use broker-provided live position data by default.
- Manual and watchlist-only rows continue through the configured market-data provider chain.

#### Charts And Analytics
- Charts use existing historical data and provider fetches.
- Trading 212 linked holdings still use the market-data provider chain for history unless broker history is added later.
- Main individual-stock charts and stock dropdowns both read from stored symbol snapshots plus memory-only live samples, and refresh as new price data arrives.
- Individual stock dropdown `1D` charts render symbol snapshots and memory-only live samples in 2-minute display buckets, then use the latest live/broker price for the final value.
- Portfolio dropdown `1D` charts value the current displayed holdings across the last 24 hours using available per-symbol snapshots/live samples, skip low-coverage timestamps, and request missing held-symbol history in the background when needed.
- The live chart samples are memory-only and do not increase historical snapshot writes.
- Risk and Allocation views use stored portfolio and historical data.
- Allocation, attribution and risk convert every position into one currency with the exchange rates Stockbar has loaded, never an estimated rate. A position that cannot be valued that way yet (for example before the first rate refresh) is left out, and Allocation says how many holdings its shares are based on; with none valued it shows no sector data.
- Holdings with no known sector appear as **Unclassified** and are left out of the diversification score.

#### Backups And Data Health
- Create a backup before large portfolio changes or broker-linking work.
- Data Health shows portfolio/cache state.
- Diagnostics shows logs with redacted sensitive values.

#### Data Sources
- **Market data**: Yahoo Finance/yfinance, FMP, Twelve Data.
- **Broker data**: Trading 212 for linked broker positions.
- **Folync data**: independent switches for line history, OHLCV, benchmarks, exchange rates, Income, Trades and Activity, plus an explicit legacy fallback switch. These controls require the Folync portfolio source to be active.
- **FMP/Twelve Data keys**: configured in Settings → Connections.
- **Trading 212 credentials**: stored in Keychain only.
- **Fetch order**: configurable for market-data fallbacks.

#### Refresh Behavior
- Trading 212 linked holdings: one bulk broker sync every 5 minutes by default when enabled.
- General market-data fallback refreshes retain the slower app/provider cadence.
- Folync portfolio snapshots are checked every 60 seconds, five seconds after each minute. Folync chart history loads on demand. All Folync requests use ETags, so an unchanged response costs little.
- Benchmarks and exchange rates depend on Folync's supplemental switches (Settings → Connections → Folync → What Stockbar reads from Folync). With **Benchmark market data** or **Exchange rates** on, that data comes from Folync and is checked on the same 60-second cycle. With it off, benchmark data such as the S&P 500 and FTSE 100 comes from the market-data providers like any other symbol, and exchange rates come from exchangerate-api.com at launch and then about once an hour. A new connection turns on each switch the server reports as ready.
- Folync checks back off after failures: a rejected token is not retried for 15 minutes, a rate limit waits as long as the server asks, and repeated failures slow the checks to every 2 and then 5 minutes.
- An enabled, usable Folync category suppresses its corresponding Python/yfinance/FMP/Twelve Data or direct exchange-rate request. Disabling it resumes the existing local pipeline.
- Freshness, partial coverage, stale cache, local fallback, and unavailable states are shown rather than represented as a valid zero.

#### Storage
- **UserDefaults**: non-secret preferences and settings.
- **Keychain**: Trading 212 API Key/API Secret, the Folync client token and the FMP and Twelve Data API keys.
- **Settings file** (`.stockbar_config.json`, readable only by your account): the provider order.
- **Core Data**: portfolio trades, trading info, historical data, portfolio snapshots.
- **Broker links**: local broker-link records keyed by broker account and instrument identity.
- **Folync supplemental cache**: separate atomic Application Support files keyed by endpoint fingerprint, scope, resource, identity, and range. ETag, payload, and receipt time are stored; bearer tokens are never cached.
- **Caches**: market quote, historical data, broker preview/sync data, and Folync supplemental data remain separate. Folync bars, rates, and benchmark overlays are not written to Core Data.
- Deactivation stops supplemental polling and removes only in-memory Folync overlays. Existing local records and the Folync disk cache remain available.

</details>

## 🩺 Troubleshooting

| Symptom | What to check |
|---|---|
| No market data at all | **Settings → Advanced → Python**: "Not set up" means Stockbar's own Python needs **Set Up**. |
| Some quotes missing | Provider fallback, yfinance or network issues. Confirm the symbol on Yahoo Finance (UK listings need `.L`). |
| FMP `403` | Usually key or plan limits; keys are redacted in logs. |
| Folync "Waiting for Keychain access" | Choose **Always Allow** in the Keychain prompt after an update or rebuild. |
| macOS will not open Stockbar after downloading it | **System Settings → Privacy & Security → Open Anyway**, once per Mac. See [Quick start](#-quick-start). |
| Settings shows the version but no update controls | Updates are off in development builds made from source. |
| An update will not install | Move Stockbar to Applications and reopen it; an app opened straight from Downloads runs from a read-only copy. |
| Menu bar item missing | A full menu bar, the notch or a menu-bar manager may hide it. |

<details>
<summary><b>More troubleshooting</b></summary>

#### Trading 212
- If Test Connection fails, verify environment selection, API Key/API Secret, and Account data permission.
- Metadata permission is recommended for reliable mapping, but preview can still work with lower-confidence mappings when account-position fields are usable.
- Orders - Execute is not needed and should not be enabled for StockBar.
- If a linked holding disappears from Trading 212, StockBar reports it as missing; deletion of the local linked holding is controlled by the Settings option.

#### Market Data
- Missing manual/watchlist quotes usually indicate provider fallback, yfinance, or network issues.
- FMP `403` messages usually indicate key/plan limits; keys are redacted in logs.
- If no market data arrives, check **Settings → Advanced → Python**; "Not set up" means Stockbar's own Python needs **Set Up**.

#### Folync Is "Waiting For Keychain Access" After An Update Or Rebuild
- macOS asks for permission before a rebuilt or re-signed app reads its saved Keychain items. Until you answer the Keychain prompt, the Folync token and API keys can't be read: Folync shows **Waiting for Keychain access**, the token field shows **Checking Keychain…**, exchange rates don't refresh and Allocation may leave out holdings that need a rate.
- Choose **Always Allow** in the prompt; everything recovers within a minute.
- This happens once after every update: each released build has a new signature, and macOS only remembers the answer for apps signed with an Apple-issued certificate.
- `bash script/develop.sh run` signs local builds with your Apple Development certificate when one is installed, so the answer is remembered across rebuilds. Without one, builds are signed ad hoc and macOS asks after every rebuild.

#### Menu Bar Item Missing
- The portfolio item is off until you turn on Settings → Menu Bar → **Show portfolio total in the menu bar**.
- A full menu bar, the notch, or a menu-bar manager can hide the portfolio item. Check the manager's hidden section first.
- Stock items also hide when **Only with an external display** is on and no external display is connected, or outside the times their menu bar schedule allows (Settings → Menu Bar → Menu Bar Schedule; a filled clock in Holdings marks a holding with its own schedule).

#### Logs
- Diagnostics shows redacted logs. **Clear Logs** asks for confirmation and offers to export a copy first.
- Log files are stored under `~/Library/Logs/com.stockbar/stockbar.log`.
- Trading 212 sync health can be confirmed by log lines like:

  ```text
  Trading 212 linked sync (auto): Synced 11 linked holdings. Deleted 0. Missing 0. Broker-only 0.
  ```

</details>

## 🛠️ Development

```bash
bash script/develop.sh build          # Debug build, signing disabled, no launch
bash script/develop.sh build-release  # The same for the Release configuration
bash script/develop.sh test           # Full XCTest suite
bash script/develop.sh python-tests   # Offline Python helper tests
bash script/develop.sh checks         # SwiftLint, entitlements, invariants, docs
bash script/develop.sh docs-check     # Documentation links and structure
bash script/develop.sh run            # Signed build and launch
```

See [Docs/Development.md](./Docs/Development.md) for test filters, isolation rules, the acceptance harness, and the release and dependency-update process.

**Contributing**
- Work on a branch and open a pull request into `testing`; CI runs the Python, tooling, lint, build and test gates, and a Release build, on every PR.
- `experimental` is used only for major changes, such as an overhaul of the app, or for temporary testing; it reaches `testing` through a promotion pull request. Everything else goes straight to `testing`.
- Every merge into `testing` publishes a testing build, and every merge into `experimental` an experimental one. Releases are tagged `vX.Y.Z` on the merged commit, and pushing the tag builds and publishes the release.
- Never commit credentials, tokens, private hostnames or personal portfolio data. The [.gitignore](./.gitignore) excludes common secret, key and local-data files.

<details>
<summary><b>🧪 Test coverage</b></summary>

- More than 1,100 XCTest tests plus offline Python tests run in CI.
- Portfolio, currency and UK pence/pound tests cover P/L, minor units, missing rates and the UK price-scale repair.
- Settings transfer tests cover encrypted round trips, wrong passwords, tampering, truncation and rollback.
- Persistence tests cover ordered and atomic saves, history loading and bounding, backups and restores (including real backup files), annotations and migrations.
- Trading 212 tests cover auth and redaction, ticker resolution (including London-listed USD ETFs), linking, empty-response safety and account re-keying.
- Folync tests cover sessions, 401/429 backoff, cache corruption, supplemental routing and partial benchmarks.
- Analytics tests cover risk, correlation, attribution, indicators, sector classification and chart reload targeting.
- Test runs use isolated defaults, storage and Keychain items and never touch the real app data.

</details>

## 🗓️ Release history

### 🆕 Version 3.9.7 (current) — Safer Python setup and fuller Folync charts

- Updated Python packages include security fixes. Choose **Set Up Automatically** if Stockbar offers it after the update.
- Python setup retries interrupted downloads and reports failed ones correctly.
- 24-hour charts leave long gaps blank.
- Folync stock charts can include Trading 212 position prices and overnight prices for US shares.
- See the [3.9.7 release notes](./Changelogs/release_notes_v3.9.7.md).

### Version 3.9.6 — Folync setup and exchange rates

- **Test Connection**, **Preview** and **Save & Activate** guide you through choosing a Folync portfolio.
- **Refresh Now** checks the saved connection and leaves your edits unsaved.
- Exchange rates show when Stockbar last checked, how old the rates are and why a refresh failed.
- Settings descriptions wrap in narrow windows.
- See the [3.9.6 release notes](./Changelogs/release_notes_v3.9.6.md).

### Version 3.9.5 — Ribbon icon and clearer Folync messages

- The new **Ribbon** icon appears in the Dock and Finder.
- **New** badges disappear when you visit a section or after 14 days.
- Folync distinguishes missing tokens, server mismatches and Keychain access problems.
- Automatic backup cleanup skips deletion when the retention date is invalid.
- See the [3.9.5 release notes](./Changelogs/release_notes_v3.9.5.md).

### Version 3.9.4 — Reminders and Glass effects

- **Reminders**: optional notifications for dividend and earnings dates on the Calendar, from a new card on the Alerts page. Ex-dividend and earnings reminders arrive on the last weekday before the date, payments on the day, at 09:00.
- Price alerts and reminders are shown while Stockbar is in front, and a click opens Alerts or Calendar.
- **Glass effects** in Settings → Appearance turns the see-through window off. In light mode the solid window is light grey.
- **Fixes** for backup restore, ticker editing, Trading 212 sync, London and foreign-currency prices, chart history, risk figures and price alerts.
- See [Changelogs/release_notes_v3.9.4.md](./Changelogs/release_notes_v3.9.4.md).

### Version 3.9.3: Last close label and Python packages

- The portfolio popover's chart no longer draws over its **Last close** label: the label moves to a clear place beside the dotted line.
- Stockbar's own Python environment installs newer supporting packages when it is set up or rebuilt, including certifi's list of trusted certificates.
- See [Changelogs/release_notes_v3.9.3.md](./Changelogs/release_notes_v3.9.3.md).

### Version 3.9.2: Menu bar schedule

- **Menu bar schedule**: choose when stock items are shown in the menu bar, for London shares, US shares and other listings, or for one holding. **Market hours** follows the exchange's calendar, with a chosen time before the open and after the close. US shares can follow pre-market and after-hours. London and US shares can stay **around the clock** until 20:00 New York on Friday. **Custom times** sets days of the week and two clock times. Every item is still shown at all times until you choose a schedule.
- See [Changelogs/release_notes_v3.9.2.md](./Changelogs/release_notes_v3.9.2.md).

### Version 3.9.1: Today from the last close, and overnight prices

- **Today's change** for a local or Trading 212 portfolio runs from the last official close: the later of the New York and London closes, with each market's holidays and short days. Before New York opens, a US share shows about no change instead of the previous session's move. The Today graph's dotted line is labelled **Last close**.
- **Overnight prices**: a US share's menu-bar item and popover show its overnight price from the 24-hour trading venues, marked **Overnight**, without changing today's change.
- See [Changelogs/release_notes_v3.9.1.md](./Changelogs/release_notes_v3.9.1.md).

### Version 3.9.0: Portfolio redesign, activity and income

- The redesigned window adds Activity, Trades, Income and Calendar. The Overview and portfolio popover show upcoming dividends and earnings.
- Switch between Today, 1 week and 1 month to see the portfolio change and each holding’s move. Folync loads multiple holdings together and reuses recently confirmed history when you return to a period.
- Company logos are optional in Holdings and stock popovers. See the [3.9.0 release notes](./Changelogs/release_notes_v3.9.0.md) for portfolio source support, privacy details and the updated keyboard shortcuts.

### Version 3.8.2: Folync chart without the wait
- **Portfolio chart**: With Folync, the popover and Overview chart draws the history saved from Folync's last answer at once, marked **Checking Folync**, and updates when Folync replies.
- **Folync outages**: A period with nothing saved says **Couldn't reach Folync** instead of asking for more stored history, and the log records why a request failed.
- See [Changelogs/release_notes_v3.8.2.md](./Changelogs/release_notes_v3.8.2.md).

### Version 3.8.1: P&L against net deposits
- **Total P&L**: With Folync as the portfolio source, total P&L in the portfolio popover and the Overview is measured against net deposits by default: the money paid in less the money taken out, the figure Folync shows as "What if not investing". Choose **Cost of Current Holdings** in Settings → General → Measure P&L Against for the old figure.
- **Fix**: "Updated" shows when a cached price was fetched, not when Stockbar received it.
- **Fix**: Price alerts save their last checked prices once per refresh.
- See [Changelogs/release_notes_v3.8.1.md](./Changelogs/release_notes_v3.8.1.md).

### Version 3.8.0: Lighter and quieter
- **Memory**: Idle memory is about a fifth lower, and stored history loads at launch in about half the time, in the project's benchmark on a made-up portfolio.
- **Refreshes**: Each price refresh uses about half the processor time. The Python helper reads and writes its cache once per refresh, and the closed portfolio popover is no longer redrawn.
- **Python helper**: **Quit Python Helper When Idle** is now on by default. The idle helper quits after 90 seconds and starts again for the next refresh. Turn it off in Settings → Advanced → Memory to keep it for 15 minutes.
- **Settings**: New **Roll Digits When Figures Change** switch, in the same section.
- **Updates**: A third channel, Experimental, for builds of the `experimental` branch, which is used only for major changes or temporary testing.
- **Fix**: Popover chart lines no longer double back across a gap in time.
- See [Changelogs/release_notes_v3.8.0.md](./Changelogs/release_notes_v3.8.0.md).

### Version 3.7.0: Self-updating
- **Updates**: Stockbar checks for new versions and installs them. Settings → General → Updates has a Stable and a Testing channel, automatic checks and Check Now.
- **Keychain**: Every credential is kept in one Keychain item, so macOS asks once after an update. Credentials from earlier versions are imported.
- **Installing**: Coming from 3.6.0 or earlier, download this version by hand once; later versions arrive through the updater.
- See [Changelogs/release_notes_v3.7.0.md](./Changelogs/release_notes_v3.7.0.md).

### Version 3.6.0: Charts, costs and broker safety
- **Charts**: The 1 Day and 1 Week charts draw nights and weekends narrow. Chart money reads the same as in the holdings table.
- **Figures**: A cost entered in another currency is converted before gains are worked out. Attribution counts holdings opened or closed in the period and says which days it measured.
- **Trading 212**: A ticker renamed by the broker is reported as missing, never deleted. Links now record the ISIN.
- **Start-up**: The full history rebuild at every launch is gone, and Folync prices are no longer overwritten in the first minute.
- **Interface**: New View menu (⌘1 to ⌘9) and Help menu.
- See [Changelogs/release_notes_v3.6.0.md](./Changelogs/release_notes_v3.6.0.md).

### Version 3.5.0: Audit fixes
- **Figures**: Attribution, risk, correlation and per-stock metrics are corrected. Sharpe and Sortino use one 4% risk-free rate, so risk figures change.
- **Refresh**: One slow symbol no longer discards a whole batch, failed refreshes are shown, and Stockbar refreshes on wake.
- **Storage**: The database no longer grows without limit. Old history is thinned weekly after a safety copy.
- **Security**: The FMP and Twelve Data API keys move to the Keychain. macOS may ask for access once.
- **Interface**: Quit from the popover no longer hangs. Chart zoom, alerts, backups and confirmations are improved.
- See [Changelogs/release_notes_v3.5.0.md](./Changelogs/release_notes_v3.5.0.md).

### Version 3.4.0: Folync status for VoiceOver
- **Accessibility**: VoiceOver reads the Folync connection status in Settings → Connections and speaks the result of Test Connection, Preview, Save & Activate, Disable and Refresh Now. Background checks announce a problem once, not every minute.
- **Refresh Now** for Folync shows progress while it runs.
- See [Changelogs/release_notes_v3.4.0.md](./Changelogs/release_notes_v3.4.0.md).

### Version 3.3.0: Export and import settings
- **Export & Import**: Settings → Advanced → Export & Import saves Stockbar to one password-protected `.stockbarexport` file, for example to move to another Mac. **Settings & Keys** holds preferences and API keys; **Everything** adds the portfolio database.
- **Fixes**: Relaunch Now and Quit after an import no longer hang. The Python Dependencies Required alert no longer offers a pip command that cannot work in Stockbar's own environment.
- See [Changelogs/release_notes_v3.3.0.md](./Changelogs/release_notes_v3.3.0.md).

### Version 3.2.0: Stockbar's own Python everywhere
- **Setup**: Settings > Advanced > Python > Set Up works on a Mac with nothing installed. Stockbar downloads a pinned, checksum-verified uv and keeps it and its Python in its own folders.
- **Python**: Apple's `/usr/bin/python3` 3.9 is no longer used. After updating, Stockbar asks once to set up its own Python, or to rebuild it (**Python Dependencies Required**) if you already had one. Choose **Set Up Automatically**.
- **Market Data**: yfinance 1.8.0; the pandas warnings on every fetch are gone.
- **Fixes**: Fetch errors say when Stockbar's Python is not set up and point to Set Up.
- See [Changelogs/release_notes_v3.2.0.md](./Changelogs/release_notes_v3.2.0.md).

### Version 3.1.1: Python security update
- **Security**: Stockbar's own Python environment installs urllib3 2.8.0 and requests 2.34.2, which fix eight published vulnerabilities. Rebuild it from Settings > Advanced > Python to pick them up.
- **Fallback**: Apple's `/usr/bin/python3` 3.9 keeps urllib3 1.26.20 and requests 2.32.5, the last versions it can run.
- **Fixes**: The launch-time dependency check reads the interpreter's Python version and checks the pins meant for it.
- See [Changelogs/release_notes_v3.1.1.md](./Changelogs/release_notes_v3.1.1.md).

### Version 3.1.0: Faster market data and Stockbar's own Python
- **Performance**: Persistent Python workers serve quotes, history and OHLC requests without restarting Python each time; live quotes load about a second faster.
- **Python**: Settings > Advanced > Python shows the interpreter in use and can set up Stockbar's own Python 3.13 environment.
- **Interface**: Shared models use Swift Observation, so only views whose data changed redraw. A holding added from the empty Holdings table appears immediately.
- **Fixes**: Settings > Menu Bar no longer crashes under VoiceOver.
- **Development**: The app compiles in Swift 6 language mode.
- See [Changelogs/release_notes_v3.1.0.md](./Changelogs/release_notes_v3.1.0.md).

<details>
<summary><b>Earlier releases (3.0.1 and older)</b></summary>

### Version 3.0.1 - Keychain And Exchange-Rate Fixes
- **Keychain**: Folync says when it is waiting for Keychain access, and a pending Keychain prompt no longer stalls Folync supplemental data.
- **Exchange Rates**: A failed rate fetch is retried after five minutes instead of an hour.
- **Logs**: Routine history trimming no longer logs a warning.
- **Development**: Local builds sign with a stable development identity when one is available, so Keychain access survives rebuilds.
- See [Changelogs/release_notes_v3.0.1.md](./Changelogs/release_notes_v3.0.1.md).

### Version 3.0.0 - Reliability And Data-Safety Release
- **Data Safety**: Stored price history is loaded and kept; recalculations never replace recorded snapshots; saves are atomic and ordered; a failed startup load can no longer lead to the stored portfolio being overwritten.
- **Crash And Broker Fixes**: Duplicate symbols no longer crash the app; an empty Trading 212 response no longer deletes linked holdings; account-label or key changes keep broker links.
- **Backups**: Safer restores, Folync-aware backups, more fields preserved, newest five always kept.
- **Folync**: Shared 401/429 backoff, corrupt-cache recovery, isolated Test Connection and Preview.
- **Correct Numbers**: Missing exchange rates no longer break totals; correct UK, ZAc and ILA minor-unit handling; single-currency analytics; fixed risk, indicator and attribution maths; honest range changes.
- **Interface**: Redesigned main window and settings, confirmations for destructive actions, removable API keys, accessibility and Reduce Motion support.
- **Upgrade**: Stored data is migrated on first launch; back up first.
- See [Changelogs/release_notes_v3.0.0.md](./Changelogs/release_notes_v3.0.0.md).

### Version 2.4.4 - Trading 212 Broker Valuation Accuracy
- **Broker Account Value**: Linked Trading 212 portfolios use the broker account value, including cash, for Net Value and portfolio summaries while a matching valuation snapshot is fresh.
- **Broker P/L**: Linked position and portfolio Total P/L use Trading 212 unrealised P/L and cost data when available; Day P/L retains Stockbar's previous-close calculation.
- **Currency Safety**: Broker values are converted from the account currency without revaluing broker-provided GBP positions through the local USD path, with GBX/GBP normalization preserved.
- **Safe Fallbacks**: Stale, invalid, missing, or account-mismatched broker snapshots fall back to the existing local portfolio calculations.
- **Resilient FX**: When live exchange-rate refresh fails, Stockbar activates the latest saved historical USD rate snapshot before relying on hard-coded fallback rates.
- See [Changelogs/release_notes_v2.4.4.md](./Changelogs/release_notes_v2.4.4.md).

### Version 2.4.3 - Embedded Settings & Live Menu Graph Polish
- **Embedded Settings**: Moved Settings into the main Stockbar window as a first-class sidebar destination.
- **Unified Settings Routing**: App menu Settings, `Cmd+,`, sidebar Settings, and menu popover Preferences now open the embedded Settings section instead of a separate popout.
- **Menu Dropdown Graphs**: `1D` stock dropdown charts use symbol snapshots/live samples, while portfolio dropdown charts reconstruct the current portfolio over the last 24 hours from current holdings plus available symbol snapshots/live samples.
- **Chart Backfill Continuity**: Main individual-stock charts now use the same stored-plus-live symbol data source as dropdown charts, and same-day historical backfills merge by timestamp instead of being discarded as duplicate days.
- **Menu Relaunch Recovery**: Sparse stock and benchmark dropdown charts now request missing history after app relaunch and refresh the open chart when snapshots arrive.
- **Portfolio 1D Coverage**: Missing held-symbol history is requested in the background when coverage is thin; low-coverage timestamps are skipped and no historical snapshot write cadence changes are made.
- **Currency Formatting Polish**: Summary cards, Holdings P/L amount mode, and menu dropdown P/L values now show currency symbols plus comma separators, with USD equivalents in brackets for non-USD summary cards.
- **Holdings Window Polish**: The main window opens within the visible screen and the Holdings table remains reachable on narrower widths.
- **Refresh Safety**: Historical snapshot cadence, provider fallback cadence, holdings, backups, and cache keys are unchanged.
- See [Changelogs/release_notes_v2.4.3.md](./Changelogs/release_notes_v2.4.3.md).

### Version 2.4.2 - Trading 212 Broker Sync & Modern UI
- **Trading 212 Broker Provider**: Added read-only connection testing, import preview, manual-match audit, broker-link persistence, and linked holding sync.
- **Secure Credentials**: Trading 212 API Key/API Secret are stored in Keychain; logs redact credentials, auth headers, account identifiers, and sensitive payload fields.
- **Broker-Primary Linked Holdings**: Linked Trading 212 holdings use broker-provided live position data by default for quantity, price, value, average cost, and P/L.
- **30-Second Broker Sync** (2.4.2; later releases default to 5 minutes): Trading 212 sync used one bulk positions refresh every 30 seconds without changing the slower market-data fallback cadence.
- **ISA/Account Labelling**: Users can configure account type and account label, including Stocks & Shares ISA.
- **Safe Linking**: Preview/import does not mutate holdings until explicit linking; broker links are keyed by broker account and instrument identity.
- **Modern Stockbar Window**: Added the first-class sidebar UI for Holdings, Charts, Risk, Allocation, Alerts, Backups, Data Health, and Diagnostics.
- **Modern Settings Window**: Added General, Menu Bar, Appearance, Data Sources, Refresh, and Advanced tabs.
- **Holdings P/L**: Added Total P/L beside Day P/L with amount/percentage toggles.
- **Fixes**: Corrected Trading 212 LSE pence/GBP cost-basis normalization and HIMS provider alias mapping.
- See [Changelogs/release_notes_v2.4.2.md](./Changelogs/release_notes_v2.4.2.md).

### Version 2.4.1 - Reliability & Portfolio Popover Release
- **Portfolio Popover**: Modernized the portfolio total popover and shared menu chart components.
- **Data Safety**: Added Core Data recovery safeguards and hardened backup, restore, import, and export flows.
- **Logging Safety**: Added canonical secret redaction across app and Python subprocess logs.
- **Responsiveness**: Moved OHLC/Python subprocess work off the UI actor with async pipe reads and timeouts.
- **Test Coverage**: Restored full Xcode test target membership and added reliability regression coverage.

### Version 2.4.0 - Portfolio Popover & Data Provider Improvements
- **Popover Improvements**: Fixed menu popover anchoring, footer layout, dismissal behavior, and updated timestamp formatting.
- **Charts & Benchmarks**: Added benchmark overlays for `^GSPC` and `^FTSE` with range-aware chart changes.
- **Menu Bar Stability**: Reused status items across refreshes to reduce menu bar reshuffling and formatting loss.
- **Data Providers**: Added symbol aliases, improved UK symbol handling, and expanded quote/historical fallbacks.
- **Persistence Fixes**: Restored deep-edit persistence and prevented benchmark helpers from persisting as user trades.

### Previous Versions
- See [Changelogs/](./Changelogs/) for detailed release notes.

</details>

---

<div align="center">

Built with Swift, SwiftUI, AppKit, Core Data and Python/yfinance.

[Releases](https://github.com/jayjay181818/StockBar/releases) · [Issues](https://github.com/jayjay181818/StockBar/issues) · [Changelogs](./Changelogs/)

<sub>Last updated: December 23, 2026 · Version 3.9.7</sub>

</div>
