"""Shared provider-symbol resolution for Stockbar's market-data scripts."""

import json
import os


def normalize_symbol_aliases(raw_aliases):
    if not isinstance(raw_aliases, dict):
        return {}
    return {str(key).upper(): str(value).upper() for key, value in raw_aliases.items()}


def resolve_provider_symbol(symbol, aliases):
    """Resolve configured aliases and legacy London suffixes for providers."""
    upper = str(symbol).upper()
    alias = aliases.get(upper)
    if alias:
        return str(alias).upper()
    if upper.endswith(".XC"):
        return upper[:-len(".XC")] + ".L"
    return upper


def load_configured_symbol_aliases():
    """Read only the alias map from the same config locations as the bridge."""
    configured_path = os.getenv("STOCKBAR_CONFIG_FILE")
    if configured_path:
        candidate_paths = [configured_path]
    else:
        home_dir = os.path.expanduser("~")
        candidate_paths = [
            os.path.join(home_dir, "Library", "Application Support", "com.stockbar", ".stockbar_config.json"),
            os.path.join(home_dir, ".stockbar_config.json"),
        ]

    for candidate in candidate_paths:
        if not candidate:
            continue
        path = os.path.expanduser(candidate)
        if not os.path.isfile(path):
            continue
        try:
            with open(path, "r", encoding="utf-8") as handle:
                config = json.load(handle)
        except (OSError, ValueError):
            return {}
        raw_aliases = config.get("SYMBOL_ALIASES", {}) if isinstance(config, dict) else {}
        return normalize_symbol_aliases(raw_aliases)
    return {}
