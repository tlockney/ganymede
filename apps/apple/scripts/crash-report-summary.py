#!/usr/bin/env python3
"""Prints a short summary of macOS crash reports (.ips) for CI logs.

A UI test whose app dies mid-test only says "Application ... is not running".
The crash report holds the reason, but it sits on the runner and in a large
artifact. This prints the part that matters into the job log: the exception,
the termination reason and the crashing thread's top frames.

Usage: crash-report-summary.py REPORT.ips [REPORT.ips ...]
"""
import json
import sys

MAX_FRAMES = 30


def load(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        text = f.read()
    # An .ips file is a one-line JSON header followed by a JSON body.
    header_line, _, body_text = text.partition("\n")
    header = json.loads(header_line)
    body = json.loads(body_text) if body_text.strip() else {}
    return header, body


def frame_line(index, frame, images):
    image = "?"
    image_index = frame.get("imageIndex")
    if isinstance(image_index, int) and 0 <= image_index < len(images):
        image = images[image_index].get("name") or "?"
    symbol = frame.get("symbol")
    if symbol:
        where = symbol
        if "symbolLocation" in frame:
            where += f" + {frame['symbolLocation']}"
    else:
        where = f"0x{frame.get('imageOffset', 0):x}"
    source = frame.get("sourceFile")
    if source:
        where += f" ({source}:{frame.get('sourceLine', '?')})"
    return f"  {index:2d}  {image:<28} {where}"


def summarize(path):
    header, body = load(path)
    out = [
        f"{header.get('app_name', '?')} {header.get('app_version', '')}"
        f" crashed at {header.get('timestamp', '?')}"
    ]
    exc = body.get("exception") or {}
    if exc:
        parts = [exc.get("type"), exc.get("signal"), exc.get("subtype")]
        out.append("Exception: " + " ".join(p for p in parts if p))
    term = body.get("termination") or {}
    if term:
        reasons = "; ".join(term.get("reasons") or [])
        out.append(
            "Termination: "
            + " ".join(str(p) for p in [term.get("namespace"), term.get("indicator")] if p)
            + (f" ({reasons})" if reasons else "")
        )
    asi = body.get("asi") or {}
    for owner, lines in asi.items():
        for line in lines if isinstance(lines, list) else [lines]:
            out.append(f"Application info ({owner}): {line}")

    images = body.get("usedImages") or []
    last_exception = body.get("lastExceptionBacktrace") or []
    if last_exception:
        out.append("Last exception backtrace:")
        for i, frame in enumerate(last_exception[:MAX_FRAMES]):
            out.append(frame_line(i, frame, images))

    threads = body.get("threads") or []
    faulting = body.get("faultingThread")
    crashed = None
    if isinstance(faulting, int) and 0 <= faulting < len(threads):
        crashed = threads[faulting]
    else:
        crashed = next((t for t in threads if t.get("triggered")), None)
    if crashed:
        name = crashed.get("name") or crashed.get("queue") or ""
        out.append(f"Crashed thread {faulting if faulting is not None else '?'} {name}".rstrip() + ":")
        for i, frame in enumerate((crashed.get("frames") or [])[:MAX_FRAMES]):
            out.append(frame_line(i, frame, images))
    return "\n".join(out)


def main(paths):
    status = 0
    for path in paths:
        print(f"== {path}")
        try:
            print(summarize(path))
        except (OSError, ValueError) as err:
            print(f"Couldn't read this report: {err}")
            status = 1
        print()
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
