# StockBar v3.9.3 Release Notes

**Status:** Implemented  
**Date:** 2026-12-08

A small update. The portfolio popover's chart no longer draws over its **Last close** label, and Stockbar's own Python environment installs newer versions of five supporting packages.

## After updating

- There is nothing to do: settings and data are unchanged.
- An existing Python environment keeps the packages it has, and keeps working. To move it to the newer ones, choose **Rebuild** in Settings → Advanced → Python.
- This version arrives through the updater. As before, allow Keychain access once after the update.

## The Last close label stays readable

The portfolio popover's chart draws a dotted line at the last close. Its **Last close** label was always at the right-hand end of that line, underneath the chart line, so on a day that ended near the last close the line ran straight through it. The label now sits just above or below the dotted line, at the right-hand end or else the left, wherever the chart line leaves room, and is drawn on top of it.

## Python packages

Setting up or rebuilding Stockbar's own Python environment, which uses a current Python, now installs these supporting packages. Each was released at least a week before it was taken:

| Package | Was | Now |
|---|---|---|
| certifi (the list of trusted certificates) | 2026.10.23 | 2026.11.20 |
| charset-normalizer | 3.5.2 | 3.5.3 |
| numpy | 2.5.4 | 2.5.5 |
| platformdirs | 4.14.5 | 4.14.8 |
| soupsieve | 4.0.1 | 4.1.3 |

The packages Stockbar pins directly and checks at launch (yfinance, pandas, requests and urllib3) are unchanged, so no setup alert appears after updating.
