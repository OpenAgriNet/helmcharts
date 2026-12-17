# Changelog

## [0.1.1] - 2026-11-30

- Emit one hook weight per Job. Admission uses weight 10 so the publish hook runs first with the default weight 5. Merge publish annotations using the existing override precedence.
