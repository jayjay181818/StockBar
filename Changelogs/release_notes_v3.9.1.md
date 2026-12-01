# StockBar v3.9.1 Release Notes

**Status:** Implemented  
**Date:** 2026-12-01

Today's change now starts from the last official close, so a US share no longer shows the previous session's move as "today" before New York opens. US shares also show their overnight price, in the menu bar and in their popover.

## After updating

- **"Today" means something slightly different for a local or Trading 212 portfolio.** It runs from the end of the most recent trading day: the later of the New York and London official closes that day. Before, each share was compared with its provider's previous close, which for a US share before New York opened was the session before last.
- **A US share's menu-bar item can show an overnight price.** Between New York's evening close and its early-morning pre-market, an item that shows a price shows the overnight price and its change, marked **Overnight**. See below.
- A Folync portfolio's day figures are unchanged: they are Folync's own.
- This version arrives through the updater. As before, allow Keychain access once after the update.

## Today's change, from the last close

At 09:13 on a Monday in the UK, Stockbar used to show each US share's Friday move as today's. Now:

| Time (UK) | US share | London share |
|---|---|---|
| Monday 09:13 | About no change: New York hasn't opened since Friday's close | Its move since Friday's close |
| Monday 17:00 (London shut, New York open) | Its move since Friday's close | Its full Monday move since Friday's close |
| Tuesday 09:00 | About no change: measured from Monday's close | Its move since Monday's close |

- **One moment for the whole portfolio.** Every holding is measured from its own market's official close at or before the end of the most recent trading day. On a day only one market trades, that market's close ends the day: after Thanksgiving, the day starts at London's Thursday close; on a UK bank holiday, at New York's.
- **Holidays and short days are known.** Stockbar carries the New York and London calendars for 2026 to 2028, with New York's early closes and London's half days on Christmas Eve and New Year's Eve.
- **Everywhere you see today's change:** the menu-bar total, the portfolio popover's Today figure and Today's movers, each stock's menu-bar item and popover (now labelled **1D P&L** on the 24h view), Holdings, the Overview, Allocation and percentage alerts. The dotted line on the Today graph is now labelled **Last close**.
- **Unknown is shown as unknown.** If Stockbar can't tell that a quote's previous close is the close it needs, for example because the quote is several days old, that holding's change shows "–" and is left out of the day total, and a percentage alert for it waits until a newer quote arrives.
- **Other exchanges are as before.** A holding listed outside New York and London is still measured from its provider's previous close.

## Overnight prices for US shares

- **In the popover.** A US share's popover shows its overnight price from the 24-hour trading venues, the time it was seen and the trading day it belongs to, and its change from the official close of the session before. When no overnight price has been seen it says **Overnight quote unavailable** or **Overnight coverage unknown**.
- **In the menu bar.** During the overnight session, a US share's item shows the overnight price and change, followed by **Overnight**. An item whose template shows the day's profit or loss (`{dayPL}`) keeps its figures and adds ☾ instead. Hover over the item to read the overnight price, when it was seen and its trading day.
- **When.** From 21:00 to about 04:00 New York time (usually 02:00 to 09:00 UK time), before each US trading day, starting with the session for Monday 7 December 2026, when the US exchanges' overnight sessions begin. The calendar behind it covers 2026 to 2028, holidays and early closes included.
- **What it doesn't change.** The overnight price doesn't change today's change, Folync's day figures or the charts.
- A move of more than 25% either way is shown without a change, since an unannounced share split can't be told apart from a real move.
- With Folync, the overnight price is Folync's own, from Folync servers that send it.
