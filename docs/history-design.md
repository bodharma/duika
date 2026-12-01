# Temperature history — approved option 2 · 1.4.0

**Last updated:** 2026-12-01

Keep quick heater controls in the tray and temperature history in a separate
window on macOS, Linux and FreeBSD. English is the primary and default interface
language, including range labels, chart legends, accessibility text and errors.
There is no language picker.

## Visible behaviour

Open **History** in the macOS panel or Unix controls window, or **History…** in
the Unix tray menu. The default is **3 hours**. The exact choices are **3 hours**,
**12 hours**, **24 hours**, **3 days** and **7 days**.

The main plot shows measured temperature near the heater and an active Auto
target as a stepped line, only when power is on, mode is Auto and the target is
known. A smaller outdoor plot shares the time axis but has its own labelled
Celsius scale. The activity strip distinguishes reported heating, thermostat
idle, fan, off and unknown state; power-on alone never means active heating.

| Platform | City selection in History |
| --- | --- |
| macOS | Click **Choose city** (or the current city), type in **City name**, then choose an automatically returned result. |
| Linux / FreeBSD | Type in **City name**, click **Search city**, then select a result from the dropdown. |

Results include region and country. Search requests English names
(`language=en`), while Unicode input, provider spelling and existing saved city
names are preserved. No city is chosen automatically. Outdoor temperature is an
Open-Meteo model estimate, not a sensor at the user's house. Show Open-Meteo and
GeoNames attribution, and the provider's last observation time. Weather/storage
errors remain visible without disabling heater controls.

## Collection and storage

Heater polling and collection start at launch, without opening either window.
Record fresh snapshots about once a minute, and on changes to power, target,
mode, reported heating state or sensor availability. Also record the actual
first near-target crossing of an eligible observed heat-up and first 15-minute
checkpoint of an observed Auto run, even between minute samples. These are
measured observations in the same schema, not estimated chart points.
Refresh weather every
15 minutes. Store timestamps as UTC seconds and render labels in local time;
weather timestamps are the provider's observation time, not the fetch time.

Collection continues while the process runs, including with windows hidden.
Closing the Unix controls window without a working tray host quits the app.
Sleep, quitting, disconnection and missing readings leave gaps. Break room and
target lines after a gap of 90 seconds and outdoor lines after 1,350 seconds
(22.5 minutes); stop each line at its last observation. Never invent past room
history or carry stale readings forward as new measurements. No background
service or login autostart is installed.

| Platform | Implementation and local data |
| --- | --- |
| macOS | SwiftUI, Apple Charts, SQLite3 and URLSession. History: `~/Library/Application Support/Duika/temperatures.sqlite`; selected city: `local.duika.mac` preferences. |
| Linux / FreeBSD | GTK 3, Cairo, Python sqlite3 and standard HTTPS. History and selected city: `$XDG_DATA_HOME/duika/history.sqlite3`, default `~/.local/share/duika/history.sqlite3`. |

Databases have owner-only permissions. Keep room histories separate by stable
heater ID and outdoor histories separate by city ID. Query only the selected
range in timestamp order; repeated device/city-and-timestamp keys update the
same observation. History is never automatically deleted. Quit before replacing
or reinstalling the app; ordinary updates preserve settings and history.

Only city queries and selected coordinates go to the weather provider, never
heater identity, LAN addresses or indoor measurements. Selected city,
coordinates, device identity and readings stay out of source, fixtures,
screenshots, commits, PRs and logs. Fixtures use synthetic data. Late replies
from an old city selection never populate the current city's plot.

## Checks and boundaries

Checks cover SQLite persistence and range queries, city/device isolation,
missing values, malformed weather replies, source attribution, gaps and steps,
sampling, collection with closed windows, all five ranges and English UI copy.
The build workflow checks macOS and Linux and runs Unix tests/build/GTK smoke
checks in a FreeBSD VM. Xvfb exercises actual GTK controls and Cairo plots using
synthetic state without contacting a heater.

Physical sensor accuracy, heater writes, live provider/LAN availability and real
desktop tray placement require separate runtime checks. A running desktop app
does not provide a 24/7 collector. Schedules, OS notifications and energy
estimates are outside this version.

See the [main guide](../README.md), [Unix guide](../unix/README.md),
[application design](design.md) and [verification details](verification.md).
The [timer and insights extension](timer-insights-design.md) specifies hover,
daily analysis and selected-range CSV export added in 1.3.0.
The [local prediction extension](prediction-design.md) adds a separate cached
30-day learning query, time-to-near-target estimates, validation details and
in-app slow-warming warnings in 1.4.0. These advisory results never become
measured chart points or CSV rows. Missing evidence is shown as an unavailable
estimate, and learning continues with the windows closed while Duika runs.
