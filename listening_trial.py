"""Listener-operated XM5 multipoint timing. Run from the logged-in Mac."""
import json
import math
import subprocess
import argparse
import tempfile
import time
import tkinter as tk
import wave
from array import array
from datetime import datetime, timezone
from pathlib import Path
from tkinter import ttk


def make_chime(path):
    rate = 16000
    cycle = array("h", (
        round(3000 * math.sin(2 * math.pi * 660 * i / rate)
              * min(1, i / 100, (2400 - i) / 100)) if i < 2400 else 0
        for i in range(4800)
    ))
    with wave.open(str(path), "wb") as wav:
        wav.setparams((1, 2, rate, 0, "NONE", "not compressed"))
        for _ in range(1000):
            wav.writeframesraw(cycle.tobytes())


def run(chime, stream, iphone_first=False):
    player = None
    start = None
    directions = ["iPhone→Mac", "Mac→iPhone"] if iphone_first else ["Mac→iPhone", "iPhone→Mac"]
    direction = directions[0]
    root = tk.Tk()
    root.title("XM5 양방향 청취 시험")
    frame = ttk.Frame(root, padding=20)
    frame.pack()
    message = tk.StringVar()
    ttk.Label(frame, textvariable=message, wraplength=480, justify="left").pack(pady=8)
    button = ttk.Button(frame)
    button.pack(fill="x", pady=6)

    def record(event, **fields):
        row = dict(time=datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
                   direction=direction, event=event, **fields)
        stream.write(json.dumps(row, ensure_ascii=False) + "\n")
        stream.flush()
        print(row, flush=True)

    def stage(instruction, label, action):
        message.set(instruction)
        button.configure(text=label, command=action)

    def stop_audio():
        if player is not None and player.poll() is None:
            player.terminate()
            player.wait()

    def play():
        nonlocal player
        player = subprocess.Popen(["afplay", str(chime)])
        if direction == "Mac→iPhone":
            stage("XM5에서 삐 소리를 확인한 뒤 iPhone 음성을 재생하세요. 여전히 삐 소리가 들리면 아래를 누르세요.",
                  "Mac 소리 확인 · 삐 소리 중지 및 측정 시작", begin)
        else:
            stage("XM5에서 iPhone 음성이 계속 들리는지 확인하세요. iPhone의 일시정지와 아래 버튼을 동시에 누르세요.",
                  "iPhone 일시정지와 동시에 측정 시작", begin)

    def begin():
        nonlocal start
        if player.poll() is not None:
            record("test_audio_ended", exit_code=player.returncode)
            stage("Mac 시험음이 종료되었습니다. iPhone 재생 상태를 다시 준비해 주세요.", "시험음 다시 시작", play)
            return
        start = time.monotonic_ns()
        if direction == "Mac→iPhone":
            stop_audio()
        expected = "iPhone 음성" if direction == "Mac→iPhone" else "Mac 삐 소리"
        record("timer_start", source="Mac stop request" if direction == "Mac→iPhone" else "listener pause marker")
        stage(f"XM5에서 {expected}가 처음 들리는 순간 누르세요.", f"{expected} 들림", lambda: finish(True))

    def finish(heard):
        nonlocal direction, start
        end = time.monotonic_ns()
        device = ("iPhone" if direction == "Mac→iPhone" else "Mac") if heard else None
        record("listener_result", heard_device=device,
               switch_ms=round((end - start) / 1e6) if heard else None)
        stop_audio()
        start = None
        if direction == directions[0]:
            direction = directions[1]
            prepare()
        else:
            root.destroy()

    ttk.Button(frame, text="이 방향은 청취 미확인", command=lambda: finish(False)).pack(fill="x")
    def prepare():
        if direction == "iPhone→Mac":
            stage("iPhone에서 음악을 재생하세요. XM5에서 실제로 들리면 아래 버튼을 누르세요.",
                  "iPhone 소리 확인 · Mac 시험음 시작", play)
        else:
            stage("iPhone 음악을 일시정지하고 XM5를 착용하세요. 준비되면 Mac 시험음을 재생하세요.",
                  "Mac 시험음 시작", play)
    prepare()
    record("ready")
    try:
        root.mainloop()
    finally:
        stop_audio()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--iphone-first", action="store_true")
    args = parser.parse_args()
    directory = Path(__file__).resolve().parent / "logs"
    directory.mkdir(exist_ok=True)
    path = directory / f"listening-{datetime.now():%Y%m%d-%H%M%S-%f}.jsonl"
    print(path, flush=True)
    with tempfile.TemporaryDirectory() as temp, path.open("x", encoding="utf-8") as stream:
        chime = Path(temp) / "chime.wav"
        make_chime(chime)
        run(chime, stream, args.iphone_first)
