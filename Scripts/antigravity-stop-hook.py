#!/usr/bin/env python3
"""Antigravity (agy) Stop hook: tells QuotaPeek a turn just ended, so it can
run `agy -p /quota` for the new numbers. Fires for interactive sessions and
`agy -p` runs alike, which the statusline hook can't (print mode draws no
statusline). Sends no quota itself; agy's hook input has none.

Registered in ~/.gemini/config/hooks.json under the "quotapeek" key."""
import os
import sys

import quotapeek_hook as qp


def main():
    try:
        sys.stdin.read()  # agy writes the hook input; drain it.
    except Exception:
        pass
    # agy expects a JSON object; an empty one lets the turn end normally.
    print("{}", flush=True)
    if os.environ.get("QUOTAPEEK_AGY_PROBE"):
        return  # QuotaPeek's own /quota run; nothing changed.
    qp.send_reading("antigravity", {"event": "turn_end"})


if __name__ == "__main__":
    main()
