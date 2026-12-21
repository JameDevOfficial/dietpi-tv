# Shared components used by the fullscreen Tk screens.
mkdir -p /usr/local/lib
cat > /usr/local/lib/tv_ui.py << 'PYEOF'
#!/usr/bin/env python3
import math
import tkinter as tk

AMBER = "#F59E0B"
AMBER_SOFT = "#FBBF24"
BG_CANVAS = "#0B0B0D"
BG_CARD = "#18181D"
BG_ELEVATED = "#24242B"
BG_FOCUS = "#30240F"
BORDER_SUB = "#34343E"
CORAL = "#F87171"
IVORY = "#F4F1EA"
MINT = "#34D399"
STONE = "#A8A298"


def draw_rounded_rect(canvas, x1, y1, x2, y2, r=10, fill="", outline="", width=1, tags=()):
    """Draw a rounded polygon on a Tk Canvas and return its item id."""
    r = max(0.0, min(float(r), (x2 - x1) / 2, (y2 - y1) / 2))
    if r == 0:
        return canvas.create_rectangle(x1, y1, x2, y2, fill=fill, outline=outline, width=width, tags=tags)

    corners = (
        (x1 + r, y1 + r, 180, 270),
        (x2 - r, y1 + r, 270, 360),
        (x2 - r, y2 - r, 0, 90),
        (x1 + r, y2 - r, 90, 180),
    )
    points = []
    for cx, cy, begin, finish in corners:
        for step in range(9):
            angle = math.radians(begin + (finish - begin) * step / 8)
            points.extend((cx + r * math.cos(angle), cy + r * math.sin(angle)))
    return canvas.create_polygon(
        *points, fill=fill, outline=outline, width=width,
        smooth=True, splinesteps=12, tags=tags,
    )


class RoundedCard(tk.Canvas):
    """Canvas-backed container with rounded corners."""
    def __init__(self, parent, radius=22, bg_color=BG_CARD, border_color=BORDER_SUB,
                 border_width=1.5, pad_x=24, pad_y=18, parent_bg=BG_CANVAS, **kwargs):
        super().__init__(parent, bg=parent_bg, highlightthickness=0, bd=0, **kwargs)
        self.radius = radius
        self.bg_color = bg_color
        self.border_color = border_color
        self.border_width = border_width
        self.pad_x = pad_x
        self.pad_y = pad_y
        self.inner = tk.Frame(self, bg=bg_color)
        self._win_id = self.create_window(pad_x, pad_y, window=self.inner, anchor="nw")
        self.bind("<Configure>", self._on_resize)
        self.inner.bind("<Configure>", self._on_inner_resize)

    def set_style(self, bg_color=None, border_color=None, border_width=None):
        if bg_color is not None:
            self.bg_color = bg_color
            self.inner.configure(bg=bg_color)
        if border_color is not None:
            self.border_color = border_color
        if border_width is not None:
            self.border_width = border_width
        self._redraw()

    def _on_inner_resize(self, _event=None):
        req_h = self.inner.winfo_reqheight() + self.pad_y * 2
        if self.winfo_height() != req_h and req_h > self.pad_y * 2:
            self.configure(height=req_h)

    def _on_resize(self, event):
        self.itemconfigure(self._win_id, width=max(10, event.width - self.pad_x * 2))
        self._redraw()

    def _redraw(self):
        self.delete("card_bg")
        width = self.winfo_width()
        height = self.winfo_height()
        if width < 6 or height < 6:
            return
        inset = max(1.0, self.border_width)
        draw_rounded_rect(
            self, inset, inset, width - inset, height - inset,
            r=self.radius, fill=self.bg_color, outline=self.border_color,
            width=self.border_width, tags=("card_bg",),
        )
        self.tag_lower("card_bg")


class PillBadge(tk.Canvas):
    """Compact rounded status badge."""
    def __init__(self, parent, text="", fg=IVORY, bg=BG_ELEVATED, border=BORDER_SUB,
                 parent_bg=BG_CANVAS, font=("DejaVu Sans", 14, "bold"), pad_x=18, pad_y=8):
        super().__init__(parent, bg=parent_bg, highlightthickness=0, bd=0, height=40)
        self.fg = fg
        self.bg_fill = bg
        self.border = border
        self.font = font
        self.pad_x = pad_x
        self.pad_y = pad_y
        self.text_str = text
        self.bind("<Configure>", lambda _event: self._redraw())
        self.set_badge(text, fg, bg, border)

    def set_badge(self, text, fg=None, bg=None, border=None):
        self.text_str = text
        if fg is not None:
            self.fg = fg
        if bg is not None:
            self.bg_fill = bg
        if border is not None:
            self.border = border
        self.configure(width=max(110, len(text) * 11 + self.pad_x * 2), height=42)
        self._redraw()

    def _redraw(self):
        self.delete("all")
        width = self.winfo_width()
        height = self.winfo_height()
        if width < 10 or height < 10:
            return
        draw_rounded_rect(
            self, 2, 2, width - 2, height - 2, r=(height - 4) / 2,
            fill=self.bg_fill, outline=self.border, width=1.5,
        )
        self.create_text(width / 2, height / 2, text=self.text_str, fill=self.fg, font=self.font)


class RoundedMeter(tk.Canvas):
    """Rounded progress or slider bar."""
    def __init__(self, parent, value=0.5, fill_color=AMBER, track_color=BG_ELEVATED,
                 parent_bg=BG_CARD, height=16):
        super().__init__(parent, bg=parent_bg, highlightthickness=0, bd=0, height=height)
        self.value = max(0.0, min(1.0, float(value)))
        self.fill_color = fill_color
        self.track_color = track_color
        self.bind("<Configure>", lambda _event: self._redraw())

    def set_value(self, value, fill_color=None):
        self.value = max(0.0, min(1.0, float(value)))
        if fill_color is not None:
            self.fill_color = fill_color
        self._redraw()

    def _redraw(self):
        self.delete("all")
        width = self.winfo_width()
        height = self.winfo_height()
        if width < 8 or height < 6:
            return
        radius = height / 2
        draw_rounded_rect(self, 0, 0, width, height, r=radius, fill=self.track_color, outline="")
        fill_width = max(height, int(width * self.value)) if self.value > 0.01 else 0
        if fill_width:
            draw_rounded_rect(
                self, 0, 0, min(width, fill_width), height,
                r=radius, fill=self.fill_color, outline="",
            )


if __name__ == "__main__":
    raise SystemExit("tv_ui is a shared module and is not an application")
PYEOF
