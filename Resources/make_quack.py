"""Synthesizes quack.wav. Needs numpy. Usage: python3 make_quack.py quack.wav"""
import sys, wave
import numpy as np

RATE = 44100


def resonate(x, freq, width):
    """Two-pole filter that boosts one frequency, like a throat or bill does."""
    r = np.exp(-np.pi * width / RATE)
    a1, a2 = 2 * r * np.cos(2 * np.pi * freq / RATE), -r * r
    y = np.zeros(len(x) + 2)
    for n in range(len(x)):
        y[n + 2] = x[n] + a1 * y[n + 1] + a2 * y[n]
    return y[2:] / np.abs(y).max()


def quack(length, pitch):
    t = np.arange(int(length * RATE)) / RATE
    p = t / length
    rng = np.random.default_rng(7)
    # Pitch jumps up, then sags. A little jitter makes it raspy.
    jitter = np.interp(t, np.arange(0, length + 0.01, 0.004), rng.normal(0, 0.03, int((length + 0.01) / 0.004) + 1)[: len(np.arange(0, length + 0.01, 0.004))])
    f = pitch * (0.85 + 0.35 * np.exp(-((p - 0.2) / 0.25) ** 2) - 0.2 * p) * (1 + jitter)
    phase = np.cumsum(f) / RATE
    buzz = np.exp(-(phase % 1) * 9) - 0.11 + rng.normal(0, 0.03, len(t))  # sharp pulses
    # "Wa": the bill opens and the nasal tones take over.
    closed = resonate(buzz, 750, 180)
    opened = 1.0 * resonate(buzz, 1250, 160) + 0.8 * resonate(buzz, 2400, 260) + 0.3 * resonate(buzz, 3500, 400)
    mix = np.clip(p / 0.2, 0, 1)
    volume = np.clip(t / 0.012, 0, 1) * np.clip((length - t) / 0.07, 0, 1)
    return ((1 - mix) * closed + mix * opened) * volume


sound = np.concatenate([quack(0.24, 270), np.zeros(int(0.07 * RATE)), 0.8 * quack(0.19, 250), np.zeros(int(0.05 * RATE))])
sound = np.tanh(1.6 * sound / np.abs(sound).max())
with wave.open(sys.argv[1], "wb") as out:
    out.setparams((1, 2, RATE, 0, "NONE", ""))
    out.writeframes((sound / np.abs(sound).max() * 0.7 * 32767).astype("<i2").tobytes())
