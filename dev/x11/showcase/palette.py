"""Color transforms for a poster renderer."""

def tone(value, gamma=2.2):
    """Convert linear light to display space."""
    linear = max(0.0, min(1.0, value))

    if gamma < 1.0:
        return linear ** gamma

    exponent = 1.0 / gamma
    return linear ** exponent


def midpoint(gamma):
    return tone(0.5, gamma)
