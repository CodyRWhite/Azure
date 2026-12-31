#!/usr/bin/env python3
"""Draws the diagrams of the guides into docs/images/guides.

Each diagram comes in four files: for a wide screen and for a phone, both in light and dark colours. Change a diagram
here and run this script again; don't edit the SVG files by hand.
"""
import html
from pathlib import Path

OUTPUT = Path(__file__).resolve().parent.parent / "docs" / "images" / "guides"
FONT = "system-ui, -apple-system, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif"
THEMES = {
    "light": {"back": "#EDEAEA", "box": "#FFFFFF", "line": "#4468BB", "green": "#276749",
              "amber": "#975A16", "red": "#B42323", "text": "#1B242F", "soft": "#444A52", "off": "#B5B1B3",
              "on": "#C6F6D5"},
    "dark": {"back": "#1B242F", "box": "#212D3F", "line": "#6A8CDF", "green": "#48BB78",
             "amber": "#F6AD55", "red": "#FC8181", "text": "#F1EDED", "soft": "#B5B1B3", "off": "#5A6472",
             "on": "#276749"},
}


class Drawing:
    def __init__(self, colours, width, height, title, description):
        self.colours, self.width, self.height = colours, width, height
        self.title, self.description, self.parts = title, description, []

    def text(self, x, y, words, size=13, colour="soft", weight=400, anchor="middle"):
        self.parts.append(f'<text x="{x}" y="{y}" font-size="{size}" fill="{self.colours[colour]}" '
                          f'font-weight="{weight}" text-anchor="{anchor}">{html.escape(words)}</text>')

    def rect(self, x, y, width, height, stroke="line", fill="box", dashed=False):
        dashes = ' stroke-dasharray="5 4"' if dashed else ""
        self.parts.append(f'<rect x="{x}" y="{y}" width="{width}" height="{height}" rx="9" '
                          f'fill="{self.colours[fill]}" stroke="{self.colours[stroke]}" stroke-width="1.5"{dashes}/>')

    def box(self, x, y, width, height, title, lines=(), stroke="line", size=15):
        self.rect(x, y, width, height, stroke)
        top = y + (height - size - len(lines) * 18) / 2 + size - 1
        self.text(x + width / 2, top, title, size, "text", 700)
        for number, line in enumerate(lines):
            self.text(x + width / 2, top + 19 + number * 18, line)

    def arrow(self, path, colour="line"):
        self.parts.append(f'<path d="{path}" fill="none" stroke="{self.colours[colour]}" stroke-width="2" '
                          f'marker-end="url(#{colour})"/>')

    def number(self, x, y, value):
        self.parts.append(f'<circle cx="{x}" cy="{y}" r="12" fill="{self.colours["line"]}"/>')
        self.text(x, y + 4.5, str(value), 13, "back", 700)

    def tick(self, x, y):
        self.parts.append(f'<path d="M{x - 7} {y}l5 5l9 -10" fill="none" stroke="{self.colours["text"]}" '
                          'stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"/>')

    def svg(self):
        heads = "".join(
            f'<marker id="{name}" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="5" markerHeight="5" orient="auto">'
            f'<path d="M0 0L10 5L0 10z" fill="{self.colours[name]}"/></marker>'
            for name in ("line", "green", "red", "amber"))
        return "\n".join([
            f'<svg xmlns="http://www.w3.org/2000/svg" width="{self.width}" height="{self.height}" '
            f'viewBox="0 0 {self.width} {self.height}" role="img" aria-labelledby="t d" font-family="{FONT}">',
            f'<title id="t">{html.escape(self.title)}</title>',
            f'<desc id="d">{html.escape(self.description)}</desc>',
            f"<defs>{heads}</defs>",
            f'<rect width="{self.width}" height="{self.height}" rx="14" fill="{self.colours["back"]}"/>',
            *self.parts, "</svg>", ""])


def fork(start, end, top, middle, bottom):
    """A line from one box to another in a different column, with round corners."""
    if start == end:
        return f"M{start} {top}V{bottom}"
    turn = 8 if end > start else -8
    return (f"M{start} {top}V{middle - 8}Q{start} {middle} {start + turn} {middle}H{end - turn}"
            f"Q{end} {middle} {end} {middle + 8}V{bottom}")


def overview(colours, phone):
    words = ("The three tools, what feeds them and where the result goes",
             "Enhanced Inventory collects details from your devices and servers and writes them to Log Analytics. The "
             "TOPdesk Asset Sync reads Log Analytics, Intune and Azure, and keeps the assets in TOPdesk up to date. "
             "TOPdesk Helpdesk Reporting reads TOPdesk tickets and publishes report pages to SharePoint.")
    if phone:
        d = Drawing(colours, 360, 732, *words)
        d.box(12, 16, 162, 64, "Your devices", ["and servers"], size=14)
        d.arrow("M93 80V104")
        d.box(12, 106, 162, 64, "Enhanced Inventory", ["collects details"], "green", 14)
        d.arrow("M93 170V194", "green")
        d.box(12, 196, 162, 72, "Log Analytics", ["hardware details"], size=14)
        d.box(186, 196, 162, 72, "Intune and Azure", ["devices and servers"], size=14)
        d.arrow(fork(93, 130, 268, 290, 312))
        d.arrow(fork(267, 230, 268, 290, 312))
        d.box(12, 314, 336, 64, "TOPdesk Asset Sync", ["creates, updates and archives"], "green")
        d.arrow("M180 378V402", "green")
        d.box(12, 404, 336, 56, "TOPdesk", ["assets"])
        d.box(12, 488, 336, 56, "TOPdesk", ["tickets"])
        d.arrow("M180 544V568")
        d.box(12, 570, 336, 64, "TOPdesk Helpdesk Reporting", ["adds up each period"], "green")
        d.arrow("M180 634V658", "green")
        d.box(12, 660, 336, 56, "SharePoint", ["report pages"])
        return d
    d = Drawing(colours, 800, 392, *words)
    for x, name in ((134, "Comes From"), (400, "The Tool"), (666, "Goes To")):
        d.text(x, 30, name, 13, "soft", 700)
    rows = ((46, ("Devices and servers", ["Windows and Linux"]), ("Enhanced Inventory", ["collects details"]),
             ("Log Analytics", ["tables and workbooks"])),
            (190, ("Intune and Azure", ["devices and servers"]), ("TOPdesk Asset Sync", ["creates, updates and archives"]),
             ("TOPdesk", ["assets"])),
            (296, ("TOPdesk", ["tickets"]), ("TOPdesk Helpdesk Reporting", ["adds up each period"]),
             ("SharePoint", ["report pages"])))
    for y, source, tool, result in rows:
        d.box(24, y, 220, 72, *source)
        d.arrow(f"M244 {y + 36}H286")
        d.box(288, y, 224, 72, *tool, "green", 14)
        d.arrow(f"M512 {y + 36}H554", "green")
        d.box(556, y, 220, 72, *result)
    d.arrow(fork(666, 400, 118, 154, 188))
    return d


def inventory_flow(colours, phone):
    words = ("How the inventory gets to Log Analytics",
             "Workstations and servers send their inventory to a Function App once a day. It refuses devices that it "
             "doesn't know. Data collection rules check the shape of the data and write it to 16 tables in Log Analytics. "
             "Workbooks, queries and the TOPdesk Asset Sync read them.")
    if phone:
        d = Drawing(colours, 360, 640, *words)
        d.box(12, 16, 162, 92, "Workstations", ["Intune, once a day", "Windows"])
        d.box(186, 16, 162, 92, "Servers", ["Task or timer, daily", "Windows and Linux"])
        d.arrow(fork(93, 128, 108, 132, 156))
        d.arrow(fork(267, 128, 108, 132, 156))
        d.box(12, 158, 232, 64, "Function App", ["Is the device known?"], "line")
        d.arrow("M244 190H270", "red")
        d.box(272, 162, 76, 56, "Refused", ["if not"], "red", 13)
        d.arrow("M128 222V252", "green")
        d.box(12, 254, 232, 64, "Data collection rules", ["Is the shape right?"], "line")
        d.arrow("M128 318V348", "green")
        d.box(12, 350, 232, 64, "Log Analytics", ["16 tables"], "green")
        d.arrow("M128 414V444")
        d.rect(12, 446, 336, 178)
        for i, (name, use) in enumerate((("3 workbooks", "to look at"), ("Your own queries", "for your questions"),
                                         ("TOPdesk Asset Sync", "for your assets"))):
            d.text(180, 476 + i * 56, name, 15, "text", 700)
            d.text(180, 495 + i * 56, use)
        return d
    d = Drawing(colours, 800, 560, *words)
    d.box(110, 24, 250, 78, "Workstations", ["Intune starts it once a day", "Windows"])
    d.box(440, 24, 250, 78, "Servers", ["Daily task or systemd timer", "Windows and Linux"])
    d.arrow(fork(235, 400, 102, 140, 168))
    d.arrow(fork(565, 400, 102, 140, 168))
    d.box(270, 170, 260, 64, "Function App", ["Is the device known?"], "line")
    d.arrow("M530 202H608", "red")
    d.text(568, 194, "no", 13, "red", 600)
    d.box(610, 174, 166, 56, "Refused", ["nothing is stored"], "red")
    d.arrow("M400 234V272", "green")
    d.text(412, 258, "yes", 13, "green", 600, "start")
    d.box(270, 274, 260, 64, "Data collection rules", ["Is the data in the right shape?"], "line")
    d.arrow("M400 338V376", "green")
    d.box(270, 378, 260, 64, "Log Analytics", ["16 tables"], "green")
    for x, name in ((142, "3 workbooks"), (400, "Your own queries"), (658, "TOPdesk Asset Sync")):
        d.arrow(fork(400, x, 442, 466, 486))
        d.box(x - 112, 488, 224, 50, name)
    return d


def inventory_checks(colours, phone):
    words = ("What the Function App checks",
             "For a workstation: the tenant, the format of the device ID, whether Entra ID knows the device and whether it "
             "is enabled. For a server: the resource ID, the subscription, whether Azure finds it, whether Arc is connected "
             "or the VM is deployed, and the machine ID. One no, and the upload is refused with HTTP 403.")
    columns = (("Upload from a workstation", ("It names your tenant", "The device ID has the right format",
                                              "Entra ID knows the device", "The device is enabled there")),
               ("Upload from a server", ("The resource ID is complete", "The subscription is allowed",
                                         "Azure can find the server", "Arc is connected, or the VM deployed",
                                         "The machine ID matches")))

    def column(x, y, width, rows, title, checks):
        d.rect(x, y, width, 52 + rows * 36)
        d.text(x + width / 2, y + 29, title, 15, "text", 700)
        for i, check in enumerate(checks):
            d.number(x + 26, y + 58 + i * 36, i + 1)
            d.text(x + 48, y + 62.5 + i * 36, check, 14, "text", 400, "start")

    if phone:
        d = Drawing(colours, 360, 654, *words)
        column(12, 14, 336, 4, *columns[0])
        column(12, 224, 336, 5, *columns[1])
        d.arrow("M180 456V484")
        d.box(100, 486, 160, 46, "All yes?", (), "line")
        d.arrow("M100 509H101Q93 509 93 517V566", "green")
        d.arrow("M260 509H259Q267 509 267 517V566", "red")
        d.text(82, 550, "yes", 13, "green", 600, "end")
        d.text(278, 550, "no", 13, "red", 600, "start")
        d.box(12, 568, 162, 72, "Stored", ["in Log Analytics"], "green")
        d.box(186, 568, 162, 72, "Refused", ["with HTTP 403"], "red")
        return d
    d = Drawing(colours, 800, 484, *words)
    column(40, 24, 340, 5, *columns[0])
    column(420, 24, 340, 5, *columns[1])
    d.arrow(fork(210, 400, 256, 280, 304))
    d.arrow(fork(590, 400, 256, 280, 304))
    d.box(290, 306, 220, 50, "All yes?", (), "line")
    d.arrow("M290 331H218Q210 331 210 339V386", "green")
    d.arrow("M510 331H582Q590 331 590 339V386", "red")
    d.text(250, 322, "yes", 13, "green", 600)
    d.text(550, 322, "no", 13, "red", 600)
    d.box(40, 388, 340, 72, "Stored", ["written to the tables in Log Analytics"], "green")
    d.box(420, 388, 340, 72, "Refused", ["HTTP 403, nothing is stored"], "red")
    return d


def sync_flow(colours, phone):
    words = ("Where the asset sync gets its data",
             "Intune knows the devices, Log Analytics has the hardware details and Azure knows the servers. The asset sync "
             "combines them, and creates, updates or archives assets in TOPdesk.")
    sources = (("Intune", ["devices, users", "and compliance"]), ("Log Analytics", ["hardware details", "from the inventory"]),
               ("Azure", ["VMs, Arc, Azure Local", "and vCenter"]))
    sync = ("Asset sync", ["matches the devices to their assets", "and picks the right template"])
    results = (("Create", ["the asset is not", "in TOPdesk yet"], "green"), ("Update", ["the asset is there", "already"], "line"),
               ("Archive", ["the run did not", "see the device"], "amber"))
    if phone:
        d = Drawing(colours, 360, 560, *words)
        for i, (name, lines) in enumerate(sources):
            d.box(12, 14 + i * 70, 336, 60, name, [" ".join(lines)], "line")
        d.arrow("M180 214V246")
        d.box(12, 248, 336, 82, *sync)
        d.arrow("M180 330V360")
        for i, (name, lines, colour) in enumerate(results):
            d.box(12, 362 + i * 64, 336, 56, name, [" ".join(lines)], colour)
        return d
    d = Drawing(colours, 800, 420, *words)
    for i, (name, lines) in enumerate(sources):
        d.box(40 + i * 250, 24, 220, 82, name, lines, "line")
        d.arrow(fork(150 + i * 250, 400, 106, 138, 166))
    d.box(250, 168, 300, 82, *sync)
    for i, (name, lines, colour) in enumerate(results):
        d.arrow(fork(400, 150 + i * 250, 250, 282, 312), colour)
        d.box(40 + i * 250, 314, 220, 82, name, lines, colour)
    return d


def sync_stages(colours, phone):
    words = ("What each stage turns on",
             "The dry run looks at everything and writes nothing. The first real run writes devices only. Then come servers, "
             "corrections and archiving, one at a time. The nightly run does all of it.")
    parts = ("Devices", "Servers", "Corrections", "Archiving")
    stages = (("Dry run", None), ("First run", 1), ("+ Servers", 2), ("+ Corrections", 3), ("+ Archiving", 4),
              ("Every night", 4))

    def cell(x, y, width, height, part, active):
        if active is None:
            d.rect(x, y, width, height, "line", dashed=True)
            d.text(x + width / 2, y + height / 2 + 4.5, "look", 12)
        elif part < active:
            d.rect(x, y, width, height, "green", "on")
            d.tick(x + width / 2, y + height / 2)
        else:
            d.rect(x, y, width, height, "off", "back")
            d.text(x + width / 2, y + height / 2 + 4.5, "off", 12)

    if phone:
        d = Drawing(colours, 360, 326, *words)
        for part, name in enumerate(parts):
            d.text(137 + part * 63, 30, name, 11, "text", 700)
        for row, (name, active) in enumerate(stages):
            d.text(98, 62 + row * 46, name, 12, "text", 600, "end")
            for part in range(4):
                cell(108 + part * 63, 40 + row * 46, 57, 36, part, active)
        return d
    d = Drawing(colours, 800, 240, *words)
    for row, name in enumerate(parts):
        d.text(120, 71 + row * 46, name, 14, "text", 600, "end")
    for column, (name, active) in enumerate(stages):
        d.text(184 + column * 108, 34, name, 13, "text", 700)
        for part in range(4):
            cell(134 + column * 108, 46 + part * 46, 100, 38, part, active)
    return d


def report_calendar(colours, phone):
    words = ("What the monthly schedule publishes",
             "The run on the first of each month publishes the month that ended. In April, July, October and January it also "
             "closes a quarter, and in January the year. This example has a fiscal year that starts in January.")
    months = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split()
    runs = months[1:] + months[:1]
    if phone:
        d = Drawing(colours, 360, 550, *words)
        for x, name in ((50, "Run on"), (140, "Month"), (230, "Quarter"), (313, "Year")):
            d.text(x, 30, name, 13, "text", 700)
        for i in range(12):
            y = 42 + i * 38
            d.text(50, y + 21, "1 " + runs[i], 14, "line", 700)
            d.rect(100, y, 80, 32)
            d.text(140, y + 21, months[i], 13, "text", 600)
            if i % 3 == 2:
                d.rect(190, y - 76, 80, 108, "green")
                d.text(230, y - 18, f"Q{i // 3 + 1}", 14, "text", 700)
        d.rect(280, 42, 66, 450, "amber")
        d.text(313, 264, "closes", 13, "text", 600)
        d.text(313, 282, "in Jan", 13, "text", 600)
        d.text(180, 516, "In between, the open quarter and year")
        d.text(180, 534, "are published to date.")
        return d
    d = Drawing(colours, 800, 284, *words)
    d.text(24, 40, "Run on the 1st of", 13, "text", 600, "start")
    for name, y in (("Month", 90), ("Quarter", 148), ("Year", 206)):
        d.text(24, y, name, 15, "text", 700, "start")
    for i in range(12):
        x = 140 + i * 53
        d.text(x + 23.5, 40, runs[i], 14, "line", 700)
        d.rect(x, 62, 47, 46)
        d.text(x + 23.5, 90, months[i], 13, "text", 600)
        if i % 3 == 2:
            d.rect(x - 106, 120, 153, 46, "green")
            d.text(x - 29.5, 148, f"Q{i // 3 + 1}, closes in {runs[i]}", 13, "text", 600)
    d.rect(140, 178, 630, 46, "amber")
    d.text(455, 206, "The whole year, closes in January", 13, "text", 600)
    d.text(400, 258, "In between, the open quarter and year are published to date.")
    return d


DRAWINGS = {"overview": overview, "inventory-flow": inventory_flow, "inventory-checks": inventory_checks, "sync-flow": sync_flow,
            "sync-stages": sync_stages, "report-calendar": report_calendar}


def main():
    OUTPUT.mkdir(parents=True, exist_ok=True)
    for name, draw in DRAWINGS.items():
        for theme, colours in THEMES.items():
            for size in ("", "-phone"):
                (OUTPUT / f"{name}{size}-{theme}.svg").write_text(draw(colours, bool(size)).svg(), encoding="utf-8")
    print(f"{len(DRAWINGS) * 4} pictures written to {OUTPUT.name}")


if __name__ == "__main__":
    main()
