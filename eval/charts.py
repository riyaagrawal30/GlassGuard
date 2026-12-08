"""Makes the demo-day figures for the participant classifier, as PNGs in eval/figures/<split>_*.png:

  tradeoff      leak rate and over-blur rate as the XGBoost threshold moves, with the baseline for reference
  compare       F1, leak rate, over-blur rate: baseline vs. XGBoost at two thresholds
  confusion     XGBoost confusion matrix at the chosen threshold
  features      which features the model leans on most

Thresholds are fixed from val (0.55 = chosen, lowest leak with F1 >= baseline; 0.35 = best F1 on val),
so running this on test or real_test only reports, it never re-tunes.

Run from the repo root:  python -m eval.charts --split val
Add --dark for the same figures on a dark background (for the dark slides): <split>_<name>_dark.png

Owner: Data and evaluation lead.
"""

import argparse
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
import pandas as pd

from detectors import participants
from eval.load_tracks import load_split
from eval.run_eval import largest_face_baseline, score, track_labels

FIGURES = Path(__file__).resolve().parent / "figures"
ALT_THRESHOLD = 0.35  # best F1 on val

# Colors (reference data-viz palette, light mode)
SURFACE, TEXT, TEXT_2, MUTED = "#fcfcfb", "#0b0b0b", "#52514e", "#898781"
GRID, AXIS = "#e1e0d9", "#c3c2b7"
BLUE, ORANGE = "#2a78d6", "#eb6834"
BLUES = ["#cde2fb", "#9ec5f4", "#6da7ec", "#3987e5", "#256abf", "#184f95"]
INK_FLIP = 0.55  # confusion cells above this share get dark-background ink instead of text ink
SUFFIX = ""

# Same palette stepped for a dark background (--dark), for the dark demo-day slides.
# The second series ("ORANGE" in light mode) is the slide-deck purple here; it passes the
# colorblind check against the blue, and every purple bar carries its value label.
DARK = {
    "SURFACE": "#1a1a19", "TEXT": "#f0efec", "TEXT_2": "#c3c2b7", "MUTED": "#898781",
    "GRID": "#2f2f2d", "AXIS": "#4a4a47", "BLUE": "#3987e5", "ORANGE": "#8b33d9",
    "BLUES": ["#1c2a3d", "#1d3a5e", "#224f84", "#2a66ad", "#3987e5", "#6da7ec"],
    "INK_FLIP": 0.7,
    "SUFFIX": "_dark",
}


def style(ax):
    ax.set_facecolor(SURFACE)
    for side in ("top", "right"):
        ax.spines[side].set_visible(False)
    for side in ("left", "bottom"):
        ax.spines[side].set_color(AXIS)
    ax.tick_params(colors=TEXT_2, labelsize=11)
    ax.grid(axis="y", color=GRID, linewidth=0.8)
    ax.set_axisbelow(True)


def new_figure(width=8, height=4.5):
    fig, ax = plt.subplots(figsize=(width, height), dpi=200)
    fig.patch.set_facecolor(SURFACE)
    style(ax)
    return fig, ax


def save(fig, split, name):
    FIGURES.mkdir(exist_ok=True)
    path = FIGURES / f"{split}_{name}{SUFFIX}.png"
    fig.tight_layout()
    fig.savefig(path, facecolor=SURFACE)
    plt.close(fig)
    print(f"  {path.relative_to(FIGURES.parent.parent)}")


def tradeoff(split, is_guest, p_guest, base, threshold):
    ths = np.round(np.arange(0.05, 0.951, 0.01), 2)
    sweep = [score(is_guest, p_guest >= th) for th in ths]
    leak = [s["leak_rate"] * 100 for s in sweep]
    over = [s["over_blur_rate"] * 100 for s in sweep]

    fig, ax = new_figure()
    ax.plot(ths, leak, color=BLUE, linewidth=2, label="Leak rate (bystander left unblurred)")
    ax.plot(ths, over, color=ORANGE, linewidth=2, label="Over-blur rate (guest blurred)")
    ax.axhline(base["leak_rate"] * 100, color=BLUE, linewidth=1.2, linestyle=(0, (4, 3)), alpha=0.7)
    ax.axhline(base["over_blur_rate"] * 100, color=ORANGE, linewidth=1.2, linestyle=(0, (4, 3)), alpha=0.7)
    ax.text(0.06, base["leak_rate"] * 100 + 1.5, f"baseline leak {base['leak_rate']:.0%}", color=TEXT_2, fontsize=10)
    ax.text(0.06, base["over_blur_rate"] * 100 + 1.5, f"baseline over-blur {base['over_blur_rate']:.0%}", color=TEXT_2, fontsize=10)
    ax.axvline(threshold, color=MUTED, linewidth=1)
    chosen = score(is_guest, p_guest >= threshold)
    # leak label to the right of its dot, over-blur label to the left, so neither sits on a line
    for value, color, dx, align in ((chosen["leak_rate"], BLUE, 0.015, "left"), (chosen["over_blur_rate"], ORANGE, -0.015, "right")):
        ax.plot(threshold, value * 100, "o", markersize=8, color=color, markeredgecolor=SURFACE, markeredgewidth=2)
        ax.text(threshold + dx, value * 100 + 1.5, f"{value:.0%}", color=TEXT, fontsize=11, fontweight="bold", ha=align)
    ax.text(threshold + 0.01, 97, f"chosen threshold {threshold:.2f}", color=TEXT_2, fontsize=10, va="top")
    ax.set_xlim(0.05, 0.95)
    ax.set_ylim(0, 100)
    ax.set_xlabel("XGBoost threshold (P(guest) needed to leave a face unblurred)", color=TEXT_2, fontsize=11)
    ax.set_ylabel("% of tracks", color=TEXT_2, fontsize=11)
    ax.set_title(f"Raising the threshold trades guest over-blur for fewer leaks ({split})", color=TEXT, fontsize=13, loc="left", pad=30)
    ax.legend(frameon=False, fontsize=10, labelcolor=TEXT_2, loc="lower left", bbox_to_anchor=(0, 1.0), ncol=2, borderaxespad=0.2)
    save(fig, split, "tradeoff")


def compare(split, is_guest, p_guest, base, threshold):
    models = [
        ("Baseline: largest face", base, MUTED),
        (f"XGBoost, threshold {threshold:.2f}", score(is_guest, p_guest >= threshold), BLUE),
        (f"XGBoost, threshold {ALT_THRESHOLD:.2f}", score(is_guest, p_guest >= ALT_THRESHOLD), ORANGE),
    ]
    metrics = [("f1", "F1 (higher is better)"), ("leak_rate", "Leak rate (lower is better)"),
               ("over_blur_rate", "Over-blur rate (lower is better)")]
    width = 0.26
    fig, ax = new_figure()
    x = np.arange(len(metrics))
    for k, (name, result, color) in enumerate(models):
        values = [result[m] for m, _ in metrics]
        bars = ax.bar(x + (k - 1) * width, values, width, color=color, edgecolor=SURFACE, linewidth=2, label=name)
        for bar, value, (metric, _) in zip(bars, values, metrics):
            text = f"{value:.2f}" if metric == "f1" else f"{value:.0%}"
            ax.text(bar.get_x() + bar.get_width() / 2, value + 0.015, text, ha="center", va="bottom", fontsize=10, color=TEXT)
    ax.set_xticks(x, [label for _, label in metrics], color=TEXT_2, fontsize=11)
    ax.set_ylim(0, 1)
    ax.set_ylabel("score / share of tracks", color=TEXT_2, fontsize=11)
    ax.set_title(f"Participant classifier vs. baseline ({split}, {len(is_guest):,} face tracks)", color=TEXT, fontsize=13, loc="left")
    ax.legend(frameon=False, fontsize=10, labelcolor=TEXT_2, loc="upper right")
    save(fig, split, "compare")


def confusion(split, is_guest, p_guest, threshold):
    pred = p_guest.reindex(is_guest.index) >= threshold
    counts = np.array([[(is_guest & pred).sum(), (is_guest & ~pred).sum()],
                       [(~is_guest & pred).sum(), (~is_guest & ~pred).sum()]])
    shares = counts / counts.sum(axis=1, keepdims=True)
    fig, ax = plt.subplots(figsize=(5.5, 4.5), dpi=200)
    fig.patch.set_facecolor(SURFACE)
    cmap = matplotlib.colors.ListedColormap(BLUES)
    ax.imshow(shares, cmap=cmap, vmin=0, vmax=1)
    names = [["guest kept clear", "guest blurred (over-blur)"], ["bystander LEAKED", "bystander blurred"]]
    for i in range(2):
        for j in range(2):
            ink = SURFACE if shares[i, j] > INK_FLIP else TEXT
            ax.text(j, i - 0.12, f"{shares[i, j]:.0%}", ha="center", va="center", fontsize=18, fontweight="bold", color=ink)
            ax.text(j, i + 0.12, f"{counts[i, j]:,} tracks", ha="center", va="center", fontsize=10, color=ink)
            ax.text(j, i + 0.3, names[i][j], ha="center", va="center", fontsize=9, color=ink)
    ax.set_xticks([0, 1], ["predicted guest", "predicted bystander"], color=TEXT_2, fontsize=11)
    ax.set_yticks([0, 1], ["true guest", "true bystander"], color=TEXT_2, fontsize=11)
    ax.tick_params(length=0)
    for spine in ax.spines.values():
        spine.set_visible(False)
    ax.set_title(f"XGBoost, threshold {threshold:.2f} ({split})", color=TEXT, fontsize=13, loc="left")
    save(fig, split, "confusion")


def features(split, model, top=8):
    importance = pd.Series(model.feature_importances_, index=participants.FEATURES).sort_values().tail(top)
    fig, ax = new_figure(7, 4.5)
    ax.grid(axis="y", visible=False)
    ax.grid(axis="x", color=GRID, linewidth=0.8)
    ax.barh(importance.index, importance.values, color=BLUE, edgecolor=SURFACE, linewidth=2, height=0.7)
    for name, value in importance.items():
        ax.text(value + 0.003, name, f"{value:.2f}", va="center", fontsize=10, color=TEXT)
    ax.tick_params(axis="y", labelsize=11, colors=TEXT)
    ax.set_xlabel("share of the model's total gain", color=TEXT_2, fontsize=11)
    ax.set_title("What the classifier looks at (trained on AVA train)", color=TEXT, fontsize=13, loc="left")
    save(fig, split, "features")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--split", default="val", choices=["train", "val", "test", "real_test"])
    parser.add_argument("--dark", action="store_true", help="dark background, saved as <split>_<name>_dark.png")
    args = parser.parse_args()
    if args.dark:
        globals().update(DARK)

    rows = load_split(args.split)
    is_guest = track_labels(rows)
    base = score(is_guest, largest_face_baseline(rows))
    model, threshold = participants.load_model()
    p_guest = participants.guest_probability(model, rows)

    print(f"Figures for {args.split}:")
    tradeoff(args.split, is_guest, p_guest, base, threshold)
    compare(args.split, is_guest, p_guest, base, threshold)
    confusion(args.split, is_guest, p_guest, threshold)
    features(args.split, model)


if __name__ == "__main__":
    main()
