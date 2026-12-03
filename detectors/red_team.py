"""Measure which image regions help a classifier guess the filming location."""

import numpy as np


def rank_location_clues(frame, predict_proba, *, grid_size=3):
    """Return (box, confidence_drop) pairs, sorted by largest drop first.

    predict_proba takes a BGR frame and returns a one-dimensional probability
    vector with the same location class order on every call. Boxes use the
    pipeline format (x1, y1, x2, y2, "location").
    """
    height, width = frame.shape[:2]
    if not 1 <= grid_size <= min(height, width):
        raise ValueError("grid_size must fit within the frame")

    baseline = np.asarray(predict_proba(frame), dtype=float)
    if baseline.ndim != 1 or not baseline.size or not np.isfinite(baseline).all():
        raise ValueError("Expected a finite probability vector")
    location = int(baseline.argmax())
    fill = frame.mean(axis=(0, 1))
    clues = []

    for row in range(grid_size):
        y1, y2 = row * height // grid_size, (row + 1) * height // grid_size
        for column in range(grid_size):
            x1, x2 = column * width // grid_size, (column + 1) * width // grid_size
            masked = frame.copy()
            masked[y1:y2, x1:x2] = fill
            scores = np.asarray(predict_proba(masked), dtype=float)
            if scores.shape != baseline.shape or not np.isfinite(scores).all():
                raise ValueError("Location classifier returned inconsistent scores")

            # Track the original guess even if the masked frame changes the top class.
            drop = float(baseline[location] - scores[location])
            if drop > 0:
                clues.append(((x1, y1, x2, y2, "location"), drop))

    return sorted(clues, key=lambda clue: clue[1], reverse=True)


def detect(frame):
    """Keep live location masking inactive until a classifier is available."""
    return []
