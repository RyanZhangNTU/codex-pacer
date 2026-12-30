# API price table

Codex Pacer checks `history-pricing-v1.signed` on this branch once a day while automatic update checks are on.
Its first line is an Ed25519 signature, by the update key, of the price table that follows.
`scripts/release/publish-pricing.py` on `develop` writes every commit here.
