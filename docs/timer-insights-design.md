# Off timer and history insights · 1.3.0

The user selected the heater-side off timer and history insights/export.
Keep English as the primary interface on macOS, Linux and FreeBSD; reuse the
existing native and GTK interfaces without new runtime dependencies.

## Off timer

Expose the CX3120's native timer and reported remaining minutes. Offer cancel
and 1–12 hours; display reported remaining minutes for an existing non-hour timer
without offering a new half-hour setting. Timer writes require a fresh verified identity/model, power on
and known timer fields. The device can interpret a timer set while powered off
as delayed power-on, so off-timer controls must not write in that state.
Never add a power command, replay a timed-out write, or claim success from an
acknowledgement alone. Confirm the requested timer and preserved power by readback.
The countdown comes from device observations, with its observation time visible.
Unknown or missing fields disable controls rather than inventing support.
Reject changes during the last minute of an active countdown. Cancelling an
already clear 0/0 timer performs no write. Uncertain post-write outcomes remain
visible through refresh/reconnect/restart until a verified 0/0 or an explicit
confirmed timer action, with Unix warnings scoped to their originating device.
Power cannot be checked atomically with a timer write: another controller's
power change can change its action. Do not retry or perform speculative cleanup.

Verify the field mapping and cancellation on the physical CX3120 before
presenting native operation as tested. Verification must not turn on heating,
change mode/target/oscillation, or replace a pre-existing timer. Keep a failed
or uncertain timer outcome explicit while continuing read-only observation.

## History

Add exact nearest-observation hover readings, a selected-range summary and a
daily comparison in the existing History window. Keep the five current range
choices and the separate indoor/outdoor scales. Show minimum/maximum measured
room temperature, observed heating duration, known-state coverage and net
warming rate. Daily comparison includes date, observed heating time, coverage
and measured minimum/maximum; partial days remain visible.

Only adjacent observations at most 90 seconds apart with known activity at both
endpoints contribute time. Heating means power on and status 65/66/67; power off and known idle/fan count as known
non-heating. Unknown status and long gaps contribute no duration. Split intervals
at local-calendar midnight, including daylight-saving changes. Do not extend the
last observation to the current time. Net warming rate uses continuous heating
runs of at least five minutes with valid temperatures; preserve cooling as a
negative rate and exclude gaps/missing readings. Warming uses whole actual
temperature endpoints inside the selected range, without prorating edge values.
Explain that this describes observed intervals, not a prediction or a full-day
energy measurement. Version 1.4.0 adds a separate [Heating estimate](prediction-design.md)
section; it does not change these observed summary or CSV calculations.

Hover shows actual timestamps, not interpolated measurements. Match the nearest
heater observation within 45 seconds and outdoor observation within 675 seconds;
missing fields remain blank. Separate device/city histories as before.

## CSV export

Export only raw readings in the currently displayed range and selected
device/city, via an explicit native save dialog. Snapshot the displayed data
when Export CSV is clicked. Merge heater/weather rows by UTC timestamp without
filling gaps or resampling. Columns: timestamp_utc, source, room_c, target_c,
active_target_c, outdoor_c, power_on, mode, heating_status. Missing values are
empty; an Auto target is active only while power is on and mode is Auto.
Use ISO 8601 UTC, RFC 4180 escaping and CRLF rows. Exclude addresses, identifiers,
names and coordinates. Write atomically and surface save errors without
interrupting collection. Existing history/settings require no migration.

## Verification

Cover timer boundaries, off/unknown-state rejection before write, identity
checks, confirmation and no replay. Cover history gaps, unknown states, negative
warming rates, short runs, midnight/DST splits, device/city isolation and CSV
missing values/order/active-target semantics. Exercise real GTK controls and
synthetic exports on Linux and FreeBSD; render native chart content. Keep actual
user measurements, locations and device details out of source/test artifacts.
