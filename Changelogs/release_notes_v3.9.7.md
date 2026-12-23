# Stockbar 3.9.7

Released December 23, 2026

## After you update

This version updates the Python packages Stockbar uses for market data. If Stockbar says its packages are outdated, choose **Set Up Automatically**. If you dismiss the message, use **Settings → Advanced → Python** later.

## Python setup

- Stockbar now includes urllib3 2.8.1, which fixes three high-severity security issues in the networking library it uses for Twelve Data and FMP.
- Setup tries again when a download is interrupted. If the download still fails, Stockbar says so instead of reporting a checksum mismatch. This affects Macs without `uv` or Python 3.10 or later.

## Charts

24-hour charts in the popovers and on Overview leave gaps longer than 90 minutes blank instead of drawing a line across them. Hovering over a gap no longer picks a distant price.

## Folync history

With **Settings → Connections → Folync → Historical line charts** on and a compatible server, stock charts can include:

- Trading 212 position prices for listings without Yahoo intraday prices.
- Overnight prices for eligible US shares.

When Folync has too few values for a portfolio chart, Stockbar says so.

## Smaller download

The download is about a fifth smaller, because debugging information is no longer included in the app.
