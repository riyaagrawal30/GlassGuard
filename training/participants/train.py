"""Trains the participant classifier (guest vs. bystander per face track) with XGBoost.

1. Features for every track in train and val (detectors/participants.py: track_features).
2. A small grid of settings: train on train, pick the one with the best ROC AUC on val.
3. Pick the decision threshold on val. This is a privacy tool, so take the threshold with the lowest leak rate
   (bystanders left unblurred) whose F1 is still at least the baseline's F1 on val.
4. Save the model to models/participants_xgb.json and its settings to models/participants_xgb.meta.json.

test and real_test are never touched here.

Run from the repo root:  python -m training.participants.train

Owner: Data and evaluation lead.
"""

import json

import numpy as np
import pandas as pd
from sklearn.metrics import roc_auc_score
from xgboost import XGBClassifier

from detectors.participants import FEATURES, MODEL_PATH, track_features
from eval.load_tracks import load_split
from eval.run_eval import largest_face_baseline, score, track_labels

SEED = 42
GRID = [{"max_depth": d, "learning_rate": lr} for d in (3, 5) for lr in (0.05, 0.1)]
THRESHOLDS = np.round(np.arange(0.30, 0.801, 0.05), 2)


def features_and_labels(split):
    rows = load_split(split)
    X = track_features(rows)
    y = track_labels(rows).reindex(X.index)
    return rows, X, y


def main():
    _, X_train, y_train = features_and_labels("train")
    val_rows, X_val, y_val = features_and_labels("val")
    print(f"train {len(X_train):,} tracks, val {len(X_val):,} tracks, {len(FEATURES)} features")

    # 2. settings
    best = None
    for params in GRID:
        model = XGBClassifier(n_estimators=300, subsample=0.8, colsample_bytree=0.8,
                              eval_metric="logloss", random_state=SEED, **params)
        model.fit(X_train, y_train)
        auc = roc_auc_score(y_val, model.predict_proba(X_val)[:, 1])
        print(f"  {params}: val AUC {auc:.3f}")
        if best is None or auc > best[0]:
            best = (auc, params, model)
    auc, params, model = best
    print(f"chosen {params} (val AUC {auc:.3f})")

    # 3. threshold
    baseline = score(y_val, largest_face_baseline(val_rows))
    p_guest = pd.Series(model.predict_proba(X_val)[:, 1], index=X_val.index)
    print(f"\nval, baseline: F1 {baseline['f1']:.3f}  leak {baseline['leak_rate']:.1%}  over-blur {baseline['over_blur_rate']:.1%}")
    print("val, XGBoost by threshold:")
    sweep = []
    for th in THRESHOLDS:
        s = score(y_val, p_guest >= th)
        sweep.append((th, s))
        print(f"  {th:.2f}: P {s['precision']:.3f}  R {s['recall']:.3f}  F1 {s['f1']:.3f}  "
              f"leak {s['leak_rate']:.1%}  over-blur {s['over_blur_rate']:.1%}")
    allowed = [(th, s) for th, s in sweep if s["f1"] >= baseline["f1"]]
    if allowed:
        threshold, chosen = min(allowed, key=lambda x: x[1]["leak_rate"])
        rule = "lowest leak rate with F1 >= baseline F1"
    else:
        threshold, chosen = max(sweep, key=lambda x: x[1]["f1"])
        rule = "no threshold reached the baseline's F1; took the best F1"
    print(f"chosen threshold {threshold:.2f} ({rule})")

    importance = pd.Series(model.feature_importances_, index=FEATURES).sort_values(ascending=False)
    print("\nmost useful features (gain share):")
    for name, value in importance.head(6).items():
        print(f"  {name:<20} {value:.3f}")

    # 4. save
    MODEL_PATH.parent.mkdir(exist_ok=True)
    model.save_model(MODEL_PATH)
    meta = {
        "features": FEATURES, "threshold": float(threshold), "params": params, "seed": SEED,
        "trained_on": "AVA-ActiveSpeaker v1.0, split train (100 videos)",
        "label": "track that ever speaks = guest",
        "val": {"auc": round(auc, 4), **{k: round(v, 4) if isinstance(v, float) else v for k, v in chosen.items()}},
    }
    MODEL_PATH.with_suffix(".meta.json").write_text(json.dumps(meta, indent=2))
    print(f"\nsaved {MODEL_PATH.relative_to(MODEL_PATH.parent.parent)}")


if __name__ == "__main__":
    main()
