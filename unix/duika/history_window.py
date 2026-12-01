"""Separate GTK history window with Cairo plots and explicit city selection."""

import asyncio
import sqlite3
from datetime import datetime

import gi

gi.require_version("Gtk", "3.0")
from gi.repository import Gtk  # noqa: E402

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
        self.window = Gtk.Window(title="Дуйка · Історія температури")
        self.window.set_default_size(820, 650)
        self.window.set_border_width(16)
        self.window.connect("delete-event", lambda *_: self.window.hide() or True)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        self.window.add(box)
        top = Gtk.Box(spacing=10)
        self.ranges = Gtk.ComboBoxText()
        for hours, label in RANGES:
            self.ranges.append(str(hours), label)
        self.ranges.set_active_id("3")
        self.ranges.connect("changed", self.change_range)
        top.pack_start(Gtk.Label(label="Період"), False, False, 0)
        top.pack_start(self.ranges, False, False, 0)
        top.pack_start(Gtk.Label(label="Біля дуйки · активна ціль Авто"), True, True, 0)
        box.pack_start(top, False, False, 0)
        self.canvas = Gtk.DrawingArea()
        self.canvas.set_size_request(580, 360)
        self.canvas.connect("draw", self.draw)
        self.canvas.set_tooltip_text(
            "Синя: біля дуйки; помаранчева сходинками: активна ціль Авто; зелена: надворі. Прогалини означають відсутні дані."
        )
        box.pack_start(self.canvas, True, True, 0)
        legend = Gtk.Label(
            label="Стан: нагрівання · очікування · вентилятор · вимкнено · невідомо"
        )
        legend.set_markup(
            'Стан: <span foreground="#ef9f76">● нагрівання</span> · <span foreground="#82c8be">● очікування</span> · <span foreground="#8caaee">● вентилятор</span> · <span foreground="#73788c">● вимкнено</span> · <span foreground="#bba6de">● невідомо</span>'
        )
        legend.set_line_wrap(True)
        box.pack_start(legend, False, False, 0)
        city_row = Gtk.Box(spacing=8)
        self.query = Gtk.Entry()
        self.query.set_placeholder_text("Назва міста")
        self.query.set_max_length(100)
        self.query.connect("activate", self.search)
        city_row.pack_start(self.query, True, True, 0)
        search = Gtk.Button(label="Знайти місто")
        search.connect("clicked", self.search)
        city_row.pack_start(search, False, False, 0)
        box.pack_start(city_row, False, False, 0)
        self.cities = Gtk.ComboBoxText()
        self.cities.set_tooltip_text("Порівняйте місто, регіон і країну перед вибором")
        self.cities.connect("changed", self.choose_city)
        box.pack_start(self.cities, False, False, 0)
        self.status = Gtk.Label()
        self.status.set_line_wrap(True)
        self.status.set_xalign(0)
        box.pack_start(self.status, False, False, 0)
        links = Gtk.Box(spacing=12)
        links.pack_start(
            Gtk.LinkButton.new_with_label(
                "https://open-meteo.com/", "Погода: Open-Meteo · CC BY 4.0"
            ),
            False,
            False,
            0,
        )
        links.pack_start(
            Gtk.LinkButton.new_with_label(
                "https://www.geonames.org/", "Пошук міст: GeoNames"
            ),
            False,
            False,
            0,
        )
        box.pack_start(links, False, False, 0)
        info = Gtk.Label(
            label="Модельна температура надворі, не домашній датчик. Час — локальний; записи зберігаються в UTC."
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
            self.history.error = "Не вдалося прочитати історію. Керування працює далі."
        location = city.label if city else "Виберіть місто для погоди"
        observed = (
            datetime.fromtimestamp(latest[0]).astimezone().strftime("%d.%m %H:%M %Z")
            if latest
            else "ще немає спостережень"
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
        self.canvas.queue_draw()

    def search(self, *_):
        query = self.query.get_text()
        self.search_generation += 1
        generation = self.search_generation
        self.status.set_text("Пошук міст…")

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
                    "Виберіть місто, регіон та країну."
                    if self.results
                    else "Місто не знайдено."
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
            self.text(context, x + 12, y + height / 2, "Немає даних за цей період")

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
            "Біля дуйки · синя / ціль Авто · помаранчева",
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
            "Надворі · зелена · власна шкала °C",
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
