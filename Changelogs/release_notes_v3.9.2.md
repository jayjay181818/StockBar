# StockBar v3.9.2 Release Notes

**Status:** Implemented  
**Date:** 2026-12-08

Each stock's menu-bar item can now follow a schedule, so a London share's item needn't stay in the menu bar for hours after London has closed. Nothing changes until you choose one: every item is still shown at all times by default.

## After updating

- **Nothing moves on its own.** Every market starts on **Always**, so the menu bar looks as it did before.
- The portfolio item isn't scheduled. A stock whose item is hidden keeps updating, and its alerts still fire.
- Settings export and import include the schedules.
- This version arrives through the updater. As before, allow Keychain access once after the update.

## Menu bar schedule

Settings → Menu Bar → **Menu Bar Schedule** has one row each for London shares, US shares and other listings. Click **Edit…** on a row to choose:

| Schedule | Shows the item |
|---|---|
| **Always** | At all times (the default) |
| **Market hours** | While its exchange trades, from a chosen time before the open until a chosen time after the close (London and US shares) |
| **Custom times** | On chosen days of the week, between two clock times |

- **Market hours follow the exchange's calendar.** London's session is 08:00–16:30 and New York's 09:30–16:00, local time. Weekends, holidays and half days come from the calendars Stockbar carries for 2026 to 2028; outside those years an item is shown at all times. The time before the open and after the close can each be none, 15 or 30 minutes, or 1, 2, 4 or 6 hours.
- **Choose the session.** Market hours follow the regular session unless you choose another:
  - US shares can follow **Pre-market and after-hours**, 04:00–20:00 New York.
  - London and US shares can follow **Around the clock**. It runs from 20:00 New York on the evening before each New York trading day until 20:00 on it, so from Sunday evening until Friday 20:00 New York, when US after-hours end. In the UK that is 01:00 on Saturday for most of the year, or midnight in the weeks when only one of the UK and US has changed its clocks.
  - A London share on Around the clock follows New York's calendar, so it stays until the US week ends.
- **Custom times** shows an item on the days you tick, between two times. The times are in the time zone the Mac was in when you first chose Custom times, which is named under them. An end at or before the start runs past midnight. For example, 07:30 to 01:00 on weekdays keeps Friday's item until 01:00 on Saturday.
- **Give one holding its own schedule.** Click the clock beside a holding's **Menu Bar** switch in Holdings. A filled clock marks a holding with its own schedule.
- **Which market a holding follows.** A London listing follows London shares and a plain US ticker follows US shares. Anything else follows Other listings, which offer Always and Custom times. So does a holding whose exchange time zone is known but isn't London's or New York's.
- **See what's shown.** Each row in Settings says whether its items are shown now and when that changes, for example "Shown now; hides Sat 01:00". Data Health's Menu Bar tile counts the items shown now and says when others are hidden by their schedule.
- **No polling.** Stockbar works out when the next item appears or disappears and wakes once at that time. It also checks after the Mac wakes and when its clock or time zone changes.
