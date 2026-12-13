"""Build a small print-ready color palette."""
from palette import tone


def swatch(rgb):
    red, green, blue = rgb

    corrected = (
        tone(red),
        tone(green),
        tone(blue),
    )

    return tuple(
        round(channel * 255)
        for channel in corrected
    )


accent = swatch((0.2, 0.8, 0.7))
