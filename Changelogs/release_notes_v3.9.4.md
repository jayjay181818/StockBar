# StockBar v3.9.4 Release Notes

**Status:** Implemented  
**Date:** 2026-12-09

Stockbar can now remind you of dividend and earnings dates, and the see-through look of the window can be turned off. This version also fixes problems found in a review of the whole app: ways a backup restore, an edit or a Trading 212 sync could lose holdings, and ways a price, a total or a chart could be wrong.

## After updating

- **Nothing changes on its own.** Glass effects stays on, and every Reminders switch starts off.
- Reminders are macOS notifications. Stockbar asks for permission only when you turn a Reminders switch on, and never when you open the page.
- Settings export and import include Glass effects and the Reminders switches.
- Chart history recorded before this version is kept as it is. Stockbar cannot tell an old estimate from a real value, so it does not change earlier points.
- This version arrives through the updater. As before, allow Keychain access once after the update.

## Reminders

The Alerts page has a new **Reminders** card under the price alerts, with three switches:

- **The day before a holding goes ex-dividend**
- **When a dividend is paid**
- **The day before earnings**

How they work:

- "The day before" is the last weekday before the date. A date on a Monday, a Saturday or a Sunday reminds you on the Friday before. A payment reminds you on its own day.
- Reminders arrive at 09:00 on their day. One that Stockbar learns of after 09:00 that day is sent straight away. One whose day has already passed when you turn its switch on is not sent.
- The notification names the holding and the event, and never an amount. It says "tomorrow" when the date is the next day, and names the day otherwise ("goes ex-dividend on Monday").
- The dates are the Calendar's. Dates the Calendar marks as estimated are skipped.
  - For a Folync portfolio, the dividend dates are Folync's.
  - For a local or Trading 212 portfolio they come from Yahoo, which gives payment dates for US shares only and no dates for funds or investment trusts. The card says so.
  - Earnings dates come from Yahoo for either.
- While any switch is on, Stockbar fetches the dates once a day, as well as when you open Income or Calendar.
- Clicking a reminder opens Calendar.

If a switch is on but macOS has never been asked (the switches came with an import, or the request was dismissed), the card says so and offers **Allow Notifications…**. If notifications are turned off for Stockbar, the Alerts page says so, for reminders and price alerts alike.

## Notifications while Stockbar is in front

macOS hides an app's notifications while that app is in front. Price alerts and reminders are now shown even while the Stockbar window is in front. Clicking a price alert opens Alerts, and clicking a reminder opens Calendar.

Two price alerts that fire together now arrive in the order they fired.

## Glass effects

**Settings → Appearance → Glass effects** is a new switch, on by default. Turned off, the window, the sidebar and the cards are solid, as with macOS's Reduce Transparency, and the layout is unchanged. The change applies at once. Menu bar popovers are not affected: macOS draws their background.

In light mode, the solid window is now light grey rather than white, so the cards stand out from it. This applies to Reduce Transparency as well. Dark mode, and light mode with Increase Contrast, keep the system's window colour.

## Fixes

### Holdings and backups

- Restoring a backup first saves a copy of your current holdings, and nothing is restored if that copy cannot be saved. Before, a portfolio Stockbar could not read was treated as empty and replaced without a copy.
- A restored portfolio is no longer undone by an old data migration the next time Stockbar starts, and a portfolio you emptied on purpose stays empty.
- Two backups made in the same second no longer overwrite each other.
- Clearing a ticker while editing it, or typing one that is already in the portfolio, no longer removes a saved holding. A ticker is saved only once it is valid and not a duplicate.
- If Stockbar cannot open its database or read the saved holdings, editing pauses and the Backups screen says how to recover.
- While Folync provides the portfolio, a backup cannot be restored over it. Switch to the local portfolio first.

### Trading 212

- With automatic deletion turned off, a sync no longer deletes a local holding, including when the switch is turned off while a sync is running.
- Relinking an instrument that Trading 212 renamed no longer deletes the holding.
- Saved links survive a portfolio that fails to load, and sync waits until the portfolio has loaded.
- Renaming the account, switching between Demo and Live, or changing the credentials makes an earlier **Preview Import** unusable, so it cannot import into the wrong account. A rename keeps the account's current value.
- A price from Trading 212 holds back an ordinary price refresh only when it is recent and from the same account and holding.

### Prices and totals

- A London share whose quote has no currency details is converted from pence once, including through older ticker forms such as `.XC`. Before, the same quote could come out 100 times too large.
- Historical prices from Twelve Data for London shares priced in pence are no longer 100 times too large.
- A holding in a currency Stockbar has no exchange rate for is no longer counted as if it were in US dollars. It shows its own currency, and Overview says the total covers only the holdings it can value.
- A total with a missing price or exchange rate is not added to the chart history, so it cannot draw a fall that did not happen.
- An after-hours price that is out of date is not used. A price keeps the time the exchange gave it, not the time Stockbar fetched it. A pre-market price keeps its own time and is compared with the previous close.
- A ticker set up as an alias of another listing uses that listing for quotes, charts and candlesticks, and that market's opening hours, including London's half days.
- A watchlist refresh no longer overwrites the price of a holding Folync provides, and Folync's values no longer appear in the local portfolio's history.
- When you change the Folync server, a request already under way can no longer use the previous server's token.

### Charts and Risk

- ROI on Charts counts only the holdings you own, not the watchlist.
- A broker account's cash no longer makes a flat portfolio look as if it had gained.
- Charts clear when you switch to another portfolio.
- Value at risk on Charts and on Risk now agree, and a run of gains no longer shows a loss.
- A missed trading day no longer hides a fall: the worst fall is measured across it, and Risk says how many trading sessions it has.

### Alerts, refresh and Overview

- A new or edited price alert that is already met waits for the price to cross its level again, rather than firing at once.
- A price alert whose notification fails to post is tried again rather than marked as fired.
- Reminders already scheduled are kept when Stockbar cannot load the portfolio at start-up.
- **Refresh Now** says what happened, such as "No prices were returned" or "Offline. Prices were not refreshed.", rather than always saying prices were refreshed. With a Folync portfolio it checks Folync too.
- Overview keeps the account you chose when two portfolios hold the same stock.
- A refresh saves its price cache once, rather than once for each holding.
