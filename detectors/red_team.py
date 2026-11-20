"""Location red-team model: guesses which campus location a frame shows, and masks the regions that most help it.

Owner: Text, plates and screens lead.
Placeholder only. It returns no boxes, so the pipeline still runs before the real model exists.
"""


def detect(frame):
    """frame is an OpenCV image (height x width x 3).
    Return a list of boxes to blur: (x1, y1, x2, y2, label), e.g. label 'location'."""
    return []
