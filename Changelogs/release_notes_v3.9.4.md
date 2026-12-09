# StockBar v3.9.4 Release Notes

**Status:** Implemented  
**Date:** 2026-12-09

Stockbar can now remind you of dividend and earnings dates, and the see-through look of the window can be turned off.

## After updating

- **Nothing changes on its own.** Glass effects stays on, and every Reminders switch starts off.
- Reminders are macOS notifications. Stockbar asks for permission only when you turn a Reminders switch on, and never when you open the page.
- Settings export and import include Glass effects and the Reminders switches.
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
