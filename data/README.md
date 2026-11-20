# data/ (not committed)

Everything in this folder except this README is git-ignored. Raw clips and labels live in the team's shared Drive folder; download them here to work locally.

```
data/
  raw/       recorded clips, one subfolder per recording session
  labels/    annotations (boxes, guest / bystander per track)
  splits/    which sessions are train and which are test
```

Rules:
- Record only teammates who agree to appear. Never publish clips with strangers.
- Keep every frame of one clip in the same split. Splits are by session, day and location, never by random frame.
- Log every session (date, place, wearer, device) so `eval/make_splits.py` can build the splits.

Owner: Data and evaluation lead.
