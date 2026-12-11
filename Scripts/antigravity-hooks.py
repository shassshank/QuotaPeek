#!/usr/bin/env python3
"""Adds or removes QuotaPeek's Stop hook in agy's hooks.json.

    antigravity-hooks.py install "<hook command>"
    antigravity-hooks.py remove

Only the "quotapeek" entry is touched; every other hook is left as it is. A
hooks.json that isn't valid JSON is never rewritten. Always exits 0 so an
install or uninstall never fails over it."""
import json
import os
import sys
import tempfile

KEY = "quotapeek"


def hooks_path():
    return os.path.expanduser(os.environ.get("QUOTAPEEK_AGY_HOOKS_PATH", "~/.gemini/config/hooks.json"))


def load(path):
    """The parsed file, {} when missing, or None when it can't be used."""
    if not os.path.exists(path) or os.path.getsize(path) == 0:
        return {}
    try:
        with open(path, encoding="utf-8-sig") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def save(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".hooks-", dir=os.path.dirname(path))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2, ensure_ascii=False)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def install(path, command):
    data = load(path)
    if data is None:
        print(f"  {path} is not valid JSON; not adding the QuotaPeek agy hook.")
        return
    wanted = {"Stop": [{"type": "command", "command": command, "timeout": 5}]}
    if data.get(KEY) == wanted:
        return
    data[KEY] = wanted
    save(path, data)
    print(f"  added the QuotaPeek Stop hook to {path}")


def remove(path):
    if not os.path.exists(path):
        return
    data = load(path)
    if data is None or KEY not in data:
        return
    del data[KEY]
    if data:
        save(path, data)
    else:
        os.unlink(path)
    print(f"  removed the QuotaPeek Stop hook from {path}")


def main(argv):
    try:
        if len(argv) == 3 and argv[1] == "install":
            install(hooks_path(), argv[2])
        elif len(argv) == 2 and argv[1] == "remove":
            remove(hooks_path())
        else:
            print("usage: antigravity-hooks.py install <command> | remove", file=sys.stderr)
    except Exception as exc:  # never break an install or uninstall
        print(f"  could not update agy hooks: {exc}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
