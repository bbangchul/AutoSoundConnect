"""Repeat the two manual Core Audio routes and save observations beside the project."""
import argparse
import json
import subprocess
import time
from datetime import datetime, timezone
from pathlib import Path
from uuid import uuid4


def timestamp():
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("probe", type=Path, help="compiled AudioProbe executable")
    parser.add_argument("headset_uid")
    parser.add_argument("fallback_uid")
    parser.add_argument("--repeat", type=int, default=2)
    parser.add_argument("--ios", default="unknown")
    parser.add_argument("--firmware", default="unknown")
    parser.add_argument("--listen", action="store_true", help="enter listener observations after each request")
    args = parser.parse_args()
    if args.repeat < 1 or args.headset_uid == args.fallback_uid:
        parser.error("Choose two different outputs and at least one repetition.")

    def probe(*command):
        start = timestamp()
        clock = time.monotonic()
        result = subprocess.run([args.probe.resolve(), *command], capture_output=True, text=True)
        return dict(start=start, end=timestamp(), elapsed_ms=round((time.monotonic() - clock) * 1000),
                    command=command, exit_code=result.returncode, events=result.stdout.splitlines(),
                    stderr=result.stderr.strip())

    def snapshot():
        return dict(audio=probe("list"), bluetooth=probe("bt", "status", args.headset_uid))

    directory = Path(__file__).resolve().parent / "logs"
    directory.mkdir(exist_ok=True)
    path = directory / f"manual-{datetime.now():%Y%m%d-%H%M%S}-{uuid4().hex[:8]}.jsonl"
    with path.open("x", encoding="utf-8") as stream:
        def record(event, **fields):
            stream.write(json.dumps(dict(time=timestamp(), event=event, **fields), ensure_ascii=False) + "\n")
            stream.flush()

        print(path, flush=True)
        initial = snapshot()
        record("environment", ios=args.ios, xm5_firmware=args.firmware, initial=initial)
        defaults = [line.split(" uid=", 1)[1].split(" [default]", 1)[0]
                    for line in initial["audio"]["events"] if " uid=" in line and " [default]" in line]
        if len(defaults) != 1:
            raise RuntimeError("Cannot identify the original output")
        original = defaults[0]
        try:
            setup = probe("select", args.fallback_uid)
            record("setup", reason="start each Mac transition on the fallback output", request=setup)
            if setup["exit_code"]:
                return 1
            for repetition in range(1, args.repeat + 1):
                for name, target in [("Mac으로 전환", args.headset_uid), ("iPhone에 양보", args.fallback_uid)]:
                    before = snapshot()
                    request = probe("select", target)
                    after = snapshot()
                    record("trial", repetition=repetition, reason=name, before=before,
                           request=request, after=after, heard_device=None, heard_switch_ms=None)
                    print(f"{repetition} · {name} · exit={request['exit_code']}", flush=True)
                    if request["exit_code"]:
                        return 1
                    if args.listen:
                        heard = input("XM5에서 들린 기기 (Mac/iPhone/무음/미확인): ").strip()
                        while True:
                            delay = input("요청부터 청취 전환까지 실측 ms (미측정은 Enter): ").strip()
                            if not delay or delay.isascii() and delay.isdigit():
                                break
                        record("listener_report", repetition=repetition, reason=name,
                               heard_device=heard or None, heard_switch_ms=int(delay) if delay else None)
                    else:
                        time.sleep(2)
        finally:
            restore = probe("select", original)
            record("restore", reason="restore baseline output", request=restore, after=snapshot())
            if restore["exit_code"]:
                raise RuntimeError("Could not restore original output")
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
