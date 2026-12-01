# Temperature history — approved option 2

Keep quick heater controls in the tray. Add a separate History window on
macOS, Linux and FreeBSD. Version: 1.2.0.
English is the primary interface language, including range labels, chart
legends, city search and error messages.

## Visible behaviour

Default range: 3 hours. Choices: 3, 12, 24, 72 and 168 hours.
The main plot shows the measured temperature near the heater and the active
Auto target as a stepped line. A smaller outdoor plot shares the time axis
but has its own labelled Celsius scale. Show an actual heating/idle/fan/off
activity strip; never equate power-on with active heating.

Choose a city inside the app using search results with region/country.
Show weather source and last observation time. Outdoor data is Open-Meteo
model temperature, not a sensor at the user's house. Keep outdoor histories
separate by city; keep room histories separate by stable heater identity.

Record a fresh heater snapshot about once a minute and on target/mode/heating
state changes. Refresh weather every 15 minutes. Store timestamps in UTC and
render in local time. Collection runs while the app is alive, including when
the tray or History window is closed. Sleep, missing readings and disconnected
periods produce gaps; never invent a past room history or carry stale readings
forward as new measurements. No background service is installed.

## Implementation

- SQLite in the platform's private application-data directory. Append data;
  do not automatically delete user history. Query only the selected range.
- macOS: existing SwiftUI app, Apple Charts, SQLite3 and URLSession.
- Unix: existing GTK app, Python sqlite3, standard HTTPS client and Cairo.
- No new heater commands, cloud credentials, telemetry or automatic power-on.
- Selected city, coordinates, device identity and readings stay out of source,
  fixtures, screenshots, commits, PRs and logs. Fixtures use synthetic data.
- Weather failures do not stop heater control or room recording. Late replies
  from a previously selected city must never populate the current city's plot.

## Scope and checks

Cover SQLite persistence/range/city/device isolation, missing values, malformed
weather replies, source attribution, gap/step representation, sampling,
collection with a closed window and all range choices. Build and test all
three platforms; exercise actual GTK controls and plots under Xvfb. Inspect a
synthetic chart render where available. Check every published file and Git
history for secrets and private identifiers before pushing one complete PR.

Deferred: 24/7 collector, schedules, notifications, CSV, consumption estimates.
