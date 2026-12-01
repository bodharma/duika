"""Separate GTK history window with Cairo plots and explicit city selection."""

import asyncio
import sqlite3
from datetime import datetime

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, Gtk  # noqa: E402

from .analysis import csv_data, nearest_observation, summarize, write_csv  # noqa: E402
from .history import RANGES, ROOM_GAP, WEATHER_GAP, segments  # noqa: E402

ROOM = (0.55, 0.67, 0.93)
TARGET = (0.94, 0.62, 0.46)
OUTDOOR = (0.65, 0.82, 0.54)
ACTIVITIES = {
    "heating": TARGET,
    "idle": (0.51, 0.78, 0.75),
    "fan": ROOM,
    "off": (0.45, 0.47, 0.55),
    "unknown": (0.73, 0.65, 0.87),
}


class HistoryWindow:
    def __init__(self, app):
        self.app, self.history = app, app.history
        self.hours = 3
        self.room, self.outdoor = [], []
        self.start = self.end = 0
        self.results = []
        self.search_generation = 0
        self.window = Gtk.Window(title="Duika · Temperature history")
        self.window.set_default_size(900, 820)
        self.window.set_border_width(16)
        self.window.connect("delete-event", lambda *_: self.window.hide() or True)
        self.window.add_events(Gdk.EventMask.VISIBILITY_NOTIFY_MASK)
        for event_name in ("focus-in-event", "map-event", "visibility-notify-event"):
            self.window.connect(event_name, self.app.prediction_event)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        self.window.add(box)
        top = Gtk.Box(spacing=10)
        self.ranges = Gtk.ComboBoxText()
        for hours, label in RANGES:
            self.ranges.append(str(hours), label)
        self.ranges.set_active_id("3")
        self.ranges.connect("changed", self.change_range)
        top.pack_start(Gtk.Label(label="Range"), False, False, 0)
        top.pack_start(self.ranges, False, False, 0)
        top.pack_start(
            Gtk.Label(label="Room near heater · active Auto target"), True, True, 0
        )
        self.export_button = Gtk.Button(label="Export CSV…")
        self.export_button.connect("clicked", self.export_csv)
        top.pack_start(self.export_button, False, False, 0)
        box.pack_start(top, False, False, 0)
        estimate = Gtk.Frame(label="Heating estimate")
        estimate_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        estimate_box.set_border_width(10)
        estimate.add(estimate_box)
        self.prediction_status = Gtk.Label()
        self.prediction_status.set_line_wrap(True)
        self.prediction_status.set_xalign(0)
        estimate_box.pack_start(self.prediction_status, False, False, 0)
        self.prediction_alert = Gtk.Label()
        self.prediction_alert.set_line_wrap(True)
        self.prediction_alert.set_xalign(0)
        self.prediction_alert.set_no_show_all(True)
        estimate_box.pack_start(self.prediction_alert, False, False, 0)
        self.prediction_progress = Gtk.Label()
        self.prediction_progress.set_line_wrap(True)
        self.prediction_progress.set_xalign(0)
        estimate_box.pack_start(self.prediction_progress, False, False, 0)
        self.prediction_details = Gtk.Label()
        self.prediction_details.set_line_wrap(True)
        self.prediction_details.set_xalign(0)
        details = Gtk.Expander(label="Validation and limits")
        details.add(self.prediction_details)
        estimate_box.pack_start(details, False, False, 0)
        box.pack_start(estimate, False, False, 0)
        self.summary = Gtk.Label()
        self.summary.set_line_wrap(True)
        self.summary.set_xalign(0)
        box.pack_start(self.summary, False, False, 0)
        self.canvas = Gtk.DrawingArea()
        self.canvas.set_size_request(580, 360)
        self.canvas.connect("draw", self.draw)
        self.canvas.add_events(
            Gdk.EventMask.POINTER_MOTION_MASK | Gdk.EventMask.LEAVE_NOTIFY_MASK
        )
        self.canvas.connect("motion-notify-event", self.hover)
        self.canvas.connect(
            "leave-notify-event",
            lambda *_: (
                self.hover_label.set_text("Move over a chart for exact observations.")
                or False
            ),
        )
        self.canvas.set_tooltip_text(
            "Blue: room near heater; orange steps: active Auto target; green: outdoors. Gaps indicate missing data."
        )
        box.pack_start(self.canvas, True, True, 0)
        self.hover_label = Gtk.Label(label="Move over a chart for exact observations.")
        self.hover_label.set_xalign(0)
        self.hover_label.set_line_wrap(True)
        self.hover_label.set_selectable(True)
        box.pack_start(self.hover_label, False, False, 0)
        self.daily_rows = Gtk.ListStore(str, str, str, str, str)
        self.daily = Gtk.TreeView(model=self.daily_rows)
        for index, label in enumerate(
            ("Local date", "Heating", "Known / coverage", "Min °C", "Max °C")
        ):
            self.daily.append_column(
                Gtk.TreeViewColumn(label, Gtk.CellRendererText(), text=index)
            )
        daily_scroll = Gtk.ScrolledWindow()
        daily_scroll.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
        daily_scroll.set_size_request(-1, 95)
        daily_scroll.add(self.daily)
        box.pack_start(daily_scroll, False, False, 0)
        note = Gtk.Label(
            label="Charts and summary show observed intervals only, not predicted values or full-day energy use."
        )
        note.set_xalign(0)
        note.set_line_wrap(True)
        box.pack_start(note, False, False, 0)
        self.export_status = Gtk.Label()
        self.export_status.set_line_wrap(True)
        self.export_status.set_xalign(0)
        box.pack_start(self.export_status, False, False, 0)
        legend = Gtk.Label(label="State: heating · idle · fan · off · unknown")
        legend.set_markup(
            'State: <span foreground="#ef9f76">● heating</span> · <span foreground="#82c8be">● idle</span> · <span foreground="#8caaee">● fan</span> · <span foreground="#73788c">● off</span> · <span foreground="#bba6de">● unknown</span>'
        )
        legend.set_line_wrap(True)
        box.pack_start(legend, False, False, 0)
        city_row = Gtk.Box(spacing=8)
        self.query = Gtk.Entry()
        self.query.set_placeholder_text("City name")
        self.query.set_max_length(100)
        self.query.connect("activate", self.search)
        city_row.pack_start(self.query, True, True, 0)
        search = Gtk.Button(label="Search city")
        search.connect("clicked", self.search)
        city_row.pack_start(search, False, False, 0)
        box.pack_start(city_row, False, False, 0)
        self.cities = Gtk.ComboBoxText()
        self.cities.set_tooltip_text(
            "Check the city, region and country before selecting"
        )
        self.cities.connect("changed", self.choose_city)
        box.pack_start(self.cities, False, False, 0)
        self.status = Gtk.Label()
        self.status.set_line_wrap(True)
        self.status.set_xalign(0)
        box.pack_start(self.status, False, False, 0)
        links = Gtk.Box(spacing=12)
        links.pack_start(
            Gtk.LinkButton.new_with_label(
                "https://open-meteo.com/", "Weather: Open-Meteo · CC BY 4.0"
            ),
            False,
            False,
            0,
        )
        links.pack_start(
            Gtk.LinkButton.new_with_label(
                "https://www.geonames.org/", "City search: GeoNames"
            ),
            False,
            False,
            0,
        )
        box.pack_start(links, False, False, 0)
        info = Gtk.Label(
            label="Outdoor model estimate, not a home sensor. Times are local; records use UTC."
        )
        info.set_line_wrap(True)
        info.set_xalign(0)
        box.pack_start(info, False, False, 0)

    def present(self):
        self.refresh()
        self.window.show_all()
        self.window.present()

    def change_range(self, widget):
        if widget.get_active_id():
            self.hours = int(widget.get_active_id())
            self.refresh()

    def refresh(self):
        self.end = self.history.clock()
        self.start = max(0, self.end - self.hours * 3600)
        self.room, self.outdoor = [], []
        city = self.history.city
        latest = None
        try:
            if self.history.store:
                if self.app.controller.device_id:
                    self.room = self.history.store.rows(
                        "room", self.app.controller.device_id, self.start, self.end
                    )
                if city:
                    self.outdoor = self.history.store.rows(
                        "outdoor", city.id, self.start, self.end
                    )
                    latest = self.history.store.latest_weather(city.id)
        except (OSError, sqlite3.Error, ValueError):
            self.history.storage_failed(
                "Could not read history. Heater controls still work."
            )
        location = city.label if city else "Select a city for weather"
        observed = (
            datetime.fromtimestamp(latest[0]).astimezone().strftime("%d.%m %H:%M %Z")
            if latest
            else "no observations yet"
        )
        self.status.set_text(
            " · ".join(
                text
                for text in (
                    location,
                    "Open-Meteo: " + observed,
                    self.history.error,
                    self.history.weather_error,
                )
                if text
            )
        )
        result = summarize(self.room, self.start, self.end)
        minimum = self.temperature_text(result.minimum)
        maximum = self.temperature_text(result.maximum)
        rate = (
            f"{result.warming_rate:+.2f} °C/h"
            if result.warming_rate is not None
            else "—"
        )
        self.summary.set_text(
            f"Room min/max: {minimum} / {maximum} · Observed heating: {self.duration_text(result.heating_seconds)} · Known coverage: {result.coverage:.0%} ({self.duration_text(result.observed_seconds)}) · Net warming: {rate}"
        )
        self.daily_rows.clear()
        for day in result.days:
            self.daily_rows.append(
                (
                    str(day.date),
                    self.duration_text(day.heating_seconds),
                    f"{self.duration_text(day.observed_seconds)} / {day.coverage:.0%}",
                    self.temperature_text(day.minimum),
                    self.temperature_text(day.maximum),
                )
            )
        self.app.render_prediction()
        self.canvas.queue_draw()

    def render_prediction(self):
        prediction = self.history.prediction
        text = self.history.prediction_message
        if (
            prediction.lower_minutes is not None
            and prediction.upper_minutes is not None
        ):
            text = (
                f"{prediction.lower_minutes}–{prediction.upper_minutes} min to near target. "
                + text
            )
        self.prediction_status.set_text(text)
        alert = prediction.alert
        self.prediction_alert.set_text(alert.message if alert else "")
        self.prediction_alert.set_visible(alert is not None)
        validation = prediction.validation
        self.prediction_progress.set_text(
            f"{validation.completed_sessions} completed sessions · {validation.evaluated_sessions}/{validation.eligible_sessions} evaluated · {validation.paired_coverage:.0%} paired coverage"
        )
        details = []
        if validation.model_mae is not None and validation.baseline_mae is not None:
            details.append(
                f"Walk-forward mean error {validation.model_mae / 60:.1f} min · warming-rate baseline {validation.baseline_mae / 60:.1f} min."
            )
        weather = (
            "weather filter used"
            if prediction.status == "available" and prediction.weather_used
            else "weather not used for ETA"
        )
        details.append(f"{prediction.analogue_count} current analogues · {weather}.")
        rate = (
            f"{prediction.historical_alert_rate:.0%}"
            if prediction.historical_alert_rate is not None
            else "not available"
        )
        details.append(
            f"Alert replay: {prediction.alert_evaluated_runs} runs · observed alert rate {rate}, not a false-positive estimate."
        )
        if alert:
            weather = (
                "weather-filtered comparisons"
                if alert.weather_used
                else "weather not used for alert"
            )
            details.append(
                f"Observed rise {alert.actual_rise:.1f} °C · typical {alert.typical_rise:.1f} °C · {alert.comparisons} comparisons · {weather}."
            )
        details.append(
            "Advisory near-heater sensor estimate, not whole-room temperature. The range is the spread of successful past heat-ups, not a confidence interval. Interrupted heat-ups are excluded. Moving the heater, ventilation or sunlight can invalidate comparisons. Real-room accuracy is unverified until enough local sessions pass validation. No automatic action."
        )
        self.prediction_details.set_text("\n".join(details))

    @staticmethod
    def temperature_text(value):
        return f"{value:.1f} °C" if value is not None else "—"

    @staticmethod
    def duration_text(seconds):
        hours, remainder = divmod(int(seconds), 3600)
        minutes, seconds = divmod(remainder, 60)
        return (
            " ".join(
                f"{value}{unit}"
                for value, unit in ((hours, "h"), (minutes, "m"), (seconds, "s"))
                if value
            )
            or "0s"
        )

    def hover(self, widget, event):
        width = max(1, widget.get_allocated_width() - 82)
        if not 62 <= event.x <= 62 + width:
            self.hover_label.set_text("Move over a chart for exact observations.")
            return False
        at = self.start + (event.x - 62) / width * (self.end - self.start)
        room = nearest_observation(self.room, at, 45)
        outdoor = nearest_observation(self.outdoor, at, 675)
        lines = []
        if room is not None:
            observed = (
                datetime.fromtimestamp(room.timestamp)
                .astimezone()
                .isoformat(sep=" ", timespec="milliseconds")
            )
            lines.append(
                f"Room {observed}: {self.temperature_text(room.temperature)} · target {self.temperature_text(room.target)} · active Auto target {self.temperature_text(room.active_target)} · {room.activity}"
            )
        else:
            lines.append("No room observation within 45 seconds.")
        if outdoor is not None:
            observed = (
                datetime.fromtimestamp(outdoor[0])
                .astimezone()
                .isoformat(sep=" ", timespec="milliseconds")
            )
            lines.append(f"Outdoors {observed}: {self.temperature_text(outdoor[1])}")
        else:
            lines.append("No outdoor observation within 675 seconds.")
        self.hover_label.set_text("\n".join(lines))
        return False

    def export_csv(self, *_):
        try:
            snapshot = csv_data(tuple(self.room), tuple(self.outdoor))
        except (ValueError, OverflowError):
            self.export_status.set_text(
                "Could not prepare CSV. Heater controls and collection continue."
            )
            return
        dialog = Gtk.FileChooserNative.new(
            "Export selected history",
            self.window,
            Gtk.FileChooserAction.SAVE,
            "Save",
            "Cancel",
        )
        dialog.set_current_name("duika-history.csv")
        dialog.set_do_overwrite_confirmation(True)
        try:
            if dialog.run() == Gtk.ResponseType.ACCEPT:
                filename = dialog.get_filename()
                if filename:
                    try:
                        write_csv(filename, snapshot)
                        self.export_status.set_text(
                            "CSV saved for the range and sources selected when Export was clicked."
                        )
                    except OSError:
                        self.export_status.set_text(
                            "Could not save CSV. Heater controls and collection continue."
                        )
        finally:
            dialog.destroy()

    def search(self, *_):
        query = self.query.get_text()
        self.search_generation += 1
        generation = self.search_generation
        self.status.set_text("Searching cities…")

        async def lookup():
            return await asyncio.to_thread(self.history.provider.search, query)

        def complete(error, result):
            if self.app.closed or generation != self.search_generation:
                return False
            self.results = result or []
            self.cities.remove_all()
            for city in self.results:
                self.cities.append(city.id, city.label)
            self.status.set_text(
                error
                or (
                    "Select the city, region and country."
                    if self.results
                    else "No city found."
                )
            )
            return False

        self.app.worker.submit(lookup(), complete)

    def choose_city(self, widget):
        selected = next(
            (city for city in self.results if city.id == widget.get_active_id()), None
        )
        if selected:
            if self.history.choose_city(selected):
                self.app.collect_weather()
            self.refresh()

    @staticmethod
    def text(context, x, y, label, size=11):
        context.set_source_rgb(0.78, 0.82, 0.96)
        context.set_font_size(size)
        context.move_to(x, y)
        context.show_text(label)

    def plot(self, context, x, y, width, height, title, series, max_gap):
        self.text(context, x, y - 10, title, 12)
        values = [
            value
            for points, _color, _step in series
            for _at, value in points
            if value is not None
        ]
        low, high = (min(values) - 1, max(values) + 1) if values else (0, 30)
        if high - low < 4:
            middle = (low + high) / 2
            low, high = middle - 2, middle + 2
        for fraction in (0, 0.5, 1):
            row_y = y + height * fraction
            context.set_source_rgb(0.3, 0.32, 0.4)
            context.move_to(x, row_y)
            context.line_to(x + width, row_y)
            context.stroke()
            self.text(context, 5, row_y + 4, f"{high - fraction * (high - low):.0f} °C")
        duration = max(1, self.end - self.start)

        def px(at):
            return x + (at - self.start) / duration * width

        def py(value):
            return y + (high - value) / (high - low) * height

        for points, color, step in series:
            context.set_source_rgb(*color)
            context.set_line_width(1.8)
            for part in segments(points, max_gap):
                context.move_to(px(part[0][0]), py(part[0][1]))
                previous = part[0][1]
                for at, value in part[1:]:
                    if step:
                        context.line_to(px(at), py(previous))
                    context.line_to(px(at), py(value))
                    previous = value
                context.stroke()
                for at, value in part:
                    context.arc(px(at), py(value), 1.6, 0, 6.2832)
                    context.fill()
        if not values:
            self.text(context, x + 12, y + height / 2, "No data for this period")

    def draw(self, widget, context):
        width, height = widget.get_allocated_width(), widget.get_allocated_height()
        context.set_source_rgb(0.188, 0.204, 0.275)
        context.paint()
        left, plot_width = 62, max(1, width - 82)
        room_height = max(70, (height - 135) * 0.65)
        outdoor_y = 45 + room_height + 56
        outdoor_height = max(45, height - outdoor_y - 32)
        self.plot(
            context,
            left,
            30,
            plot_width,
            room_height,
            "Room · blue / Auto target · orange",
            [
                ([(row.timestamp, row.temperature) for row in self.room], ROOM, False),
                (
                    [(row.timestamp, row.active_target) for row in self.room],
                    TARGET,
                    True,
                ),
            ],
            ROOM_GAP,
        )
        strip_y = 45 + room_height
        duration = max(1, self.end - self.start)
        for index, row in enumerate(self.room):
            if row.activity == "gap":
                continue
            at_end = row.timestamp
            if index + 1 < len(self.room):
                following = self.room[index + 1]
                if (
                    following.timestamp - row.timestamp <= ROOM_GAP
                    and following.activity != "gap"
                ):
                    at_end = following.timestamp
            context.set_source_rgb(*ACTIVITIES[row.activity])
            context.rectangle(
                left + (row.timestamp - self.start) / duration * plot_width,
                strip_y,
                max(2, (at_end - row.timestamp) / duration * plot_width),
                9,
            )
            context.fill()
        self.plot(
            context,
            left,
            outdoor_y,
            plot_width,
            outdoor_height,
            "Outdoors · green · separate °C scale",
            [(self.outdoor, OUTDOOR, False)],
            WEATHER_GAP,
        )
        for tick in range(5):
            at = self.start + duration * tick / 4
            label = datetime.fromtimestamp(at).astimezone().strftime("%d.%m %H:%M")
            self.text(
                context,
                left + plot_width * tick / 4 - (60 if tick == 4 else 20),
                height - 8,
                label,
                10,
            )
        return False
