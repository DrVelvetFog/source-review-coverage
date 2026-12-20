# Measured against production history

The replay model was checked against three live repositories on Git 2.50.1, using
`tools/scan.py` and `tools/scan_squash.py`.

| repository | workflow | sampled | identity | replay | residual | unexplained |
|---|---|---|---|---|---|---|
| huggingface/huggingface.js | squash | 160 squash commits | 87 | 73 | 0 | **0** |
| x402-foundation/x402 | squash | 250 squash commits | 88 | 162 | 0 | **0** |
| maziyarpanahi/openmed | merge | 400 merge commits | 336 | — | 64 | **0** |
| **total** | | **810** | **511** | **235** | **64** | **0** |

Two results matter more than the totals.

**Every merge is accounted for.** Each one is the reviewed tree exactly (`identity`), the
reviewed change replayed onto the base exactly (`replay`), or a residual the verifier
names. Nothing needed a special case.

**The check is quiet.** No false positives in any of the three repositories, and no
content found in a merge commit that was in no parent. All 64 openmed residuals are
conflict resolutions: unreviewed by construction, but ordinary.

A residual says no approval covers these bytes. It does not say they are wrong, malicious,
or even surprising. And a `replay` covers the bytes, not how they behave on the base that
moved; see [What a pass does not establish](../README.md#what-a-pass-does-not-establish).
To rerun the openmed row on your own clone, see [audit.md](audit.md).
