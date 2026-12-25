# Third-party notices

Nora's ring core (`core/`) vendors and extends MIT-licensed code from three projects:

- **open_oura** — https://github.com/Th0rgal/open_oura (rev `4f7957d`)
  `oura-protocol`, `oura-link`, `oura-analysis` — see `core/LICENSE-open_oura`.
- **open_health** — https://github.com/Th0rgal/open_health
  `oura-summary`, the patched `oura-store`, and the FFI layer that `nora-core`
  grew from — see `core/LICENSE-open_health`.

- **wav2sleep** — https://github.com/joncarter1/wav2sleep
  the released `joncarter/wav2sleep` weights (ECG and PPG encoders and shared layers, as
  half floats) in `core/crates/oura-summary/data/wav2sleep_f16.bin`, run by
  `oura-summary/src/pulse_net.rs` — see `core/LICENSE-wav2sleep`.

Local changes to vendored crates are kept minimal and listed here:

- `oura-analysis`: `sleepstaging`, `sleep_classifier`, `ibi_correction` and
  `data/sleep_stage_gbt.bin` come from open_oura rev `ef5d6c3`, without `vendor_forest`.
- `oura-link`: `parse_live_hr_frame` and `parse_acm_frame` made `pub` (used by
  `nora-core::live`).
- Git dependencies rewritten to workspace path dependencies.

Nora is not affiliated with or endorsed by Oura Health Oy.
