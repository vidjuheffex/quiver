/* SPDX-License-Identifier: GPL-3.0-or-later
 * Copyright (C) 2026 Julian Herrera
 * Assisted-by: ChatGPT:GPT-6.2
 *
 * Optional ARGB surface process.  Xlib is deliberately isolated
 * from Emacs; no private Emacs symbols, threads in the editor, or borrowed
 * display connections.  EOF/crash closes the connection and destroys its
 * root sibling.  Quiver continues to own routing and semantic geometry.
 */
#define _POSIX_C_SOURCE 200809L
#include <X11/Xlib.h>
#include <X11/Xatom.h>
#include <X11/Xutil.h>
#include <X11/extensions/shape.h>
#include <X11/extensions/Xrender.h>
#include <X11/extensions/Xfixes.h>
#include <X11/extensions/Xdamage.h>
#include <cairo.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>

#define MAX_CHAIN 32
#define MAX_DIM 8192
#define MAX_PIXELS (16u * 1024u * 1024u)
#define MAX_CURVES 100
#define MAX_LINE 65536

typedef struct {
    Window id;
    int x, y, width, height;
} Ancestor;

typedef struct {
    Ancestor chain[MAX_CHAIN];
    int count;
} Snapshot;

typedef struct {
    unsigned long serial;
    int x, y, width, height;
    double style[5];
    bool flip;
    int n;
    double curves[MAX_CURVES][8];
} Draw;

typedef struct { int x, y, width, height; } Box;

typedef struct {
    Display *dpy;
    Window parent, root, surface, cm_owner;
    Atom cm_atom, group_atom;
    Colormap colormap;
    Visual *visual;
    int screen;
    Snapshot snapshot;
    Draw draw;
    int xerror;
    bool surface_mapped, binary;
    int64_t repair_due;
    Box repair_bounds;
    Window repair_owner;
} State;

static State state;

static int error_handler(Display *dpy, XErrorEvent *event)
{
    (void)dpy;
    state.xerror = event->error_code;
    return 0;
}

static bool sync_ok(void)
{
    XSync(state.dpy, False);
    bool ok = state.xerror == 0;
    state.xerror = 0;
    return ok;
}

static int64_t monotonic_ms(void)
{
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) return 0;
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

static Box union_box(Box a, Box b)
{
    if (a.width <= 0 || a.height <= 0) return b;
    if (b.width <= 0 || b.height <= 0) return a;
    int x = a.x < b.x ? a.x : b.x;
    int y = a.y < b.y ? a.y : b.y;
    int right = a.x+a.width > b.x+b.width ? a.x+a.width : b.x+b.width;
    int bottom = a.y+a.height > b.y+b.height ? a.y+a.height : b.y+b.height;
    return (Box){x, y, right-x, bottom-y};
}

static bool snapshot(Snapshot *out);

/* Only the compositor needs synthetic damage on the underlying scene.
 * The helper's actual drawing, map and configure requests already damage
 * its own window. Never re-damage a Quiver overlay as if it were a client
 * below the overlay. */
static Window overlay_owner(Window candidate, const XWindowAttributes *attrs)
{
    if (!state.group_atom || !attrs->override_redirect ||
        attrs->class != InputOutput) return None;
    Atom type = None;
    int format = 0;
    unsigned long count = 0, remaining = 0;
    unsigned char *value = NULL;
    int result = XGetWindowProperty(state.dpy, candidate, state.group_atom,
                                    0, 1, False, XA_WINDOW, &type, &format,
                                    &count, &remaining, &value);
    Window owner = None;
    if (result == Success && type == XA_WINDOW && format == 32 &&
        count == 1 && remaining == 0 && value)
        owner = *(unsigned long *)value;
    if (value) XFree(value);
    return owner;
}

static Box surface_box(const Snapshot *s)
{
    return (Box){s->chain[0].x + state.draw.x,
                 s->chain[0].y + state.draw.y,
                 state.draw.width, state.draw.height};
}

static bool intersect(Box a, Box b, XRectangle *out)
{
    int x = a.x > b.x ? a.x : b.x;
    int y = a.y > b.y ? a.y : b.y;
    int r = a.x+a.width < b.x+b.width ? a.x+a.width : b.x+b.width;
    int bottom = a.y+a.height < b.y+b.height ? a.y+a.height : b.y+b.height;
    if (r <= x || bottom <= y ||
        x-b.x > SHRT_MAX || y-b.y > SHRT_MAX ||
        r-x > USHRT_MAX || bottom-y > USHRT_MAX) return false;
    *out = (XRectangle){(short)(x-b.x), (short)(y-b.y),
                       (unsigned short)(r-x), (unsigned short)(bottom-y)};
    return true;
}

/* The XRender damage path in Picom/Xvfb can corrupt a window after an
 * ARGB sibling changes geometry or stacking. In a spanning clip, the
 * native GTK scrollbar is itself a mapped InputOutput descendant of
 * Emacs' inner window. Damaging only the root-level WM ancestor misses
 * that drawable. Notify the affected editor subtree and mapped non-Quiver
 * root siblings. In an isolated Picom/XRender experiment, damage on a
 * shaped ARGB overlay could itself blacken the editor's child region;
 * damaging the underlying owner after that restored correct pixels.
 * Therefore never add synthetic damage to an overlay, and notify the
 * actual WM owner last. The overlay's real raster updates supply its
 * damage. Never clear, write, read back, resize or raise foreign drawables.
 *
 * Limit subtree traversal to the actual editor, and bound it independently
 * of the number of GTK children. This is a transition repair, not a
 * steady-state polling or repaint loop. */
typedef struct { Window id; XRectangle rs[2]; int count; } Notice;
#define MAX_EDITOR_DAMAGE_NODES 256
#define MAX_EDITOR_DAMAGE_DEPTH 8

static Notice damage_notice(Window id, Box bounds, Box before, Box after)
{
    Notice notice = {.id=id};
    if (intersect(before, bounds, &notice.rs[notice.count])) ++notice.count;
    if (intersect(after, bounds, &notice.rs[notice.count])) ++notice.count;
    return notice;
}

static void collect_editor_damage(Window id, Box before, Box after,
                                  Notice *notices, unsigned int *used,
                                  unsigned int *budget, unsigned int depth)
{
    if (!*budget || depth > MAX_EDITOR_DAMAGE_DEPTH) return;
    --*budget;
    XWindowAttributes attrs;
    int x, y;
    Window unused;
    if (!XGetWindowAttributes(state.dpy, id, &attrs) ||
        attrs.class != InputOutput || attrs.map_state != IsViewable ||
        !XTranslateCoordinates(state.dpy, id, state.root, 0, 0, &x, &y, &unused))
        return;
    Box bounds = {x, y, attrs.width, attrs.height};
    Notice notice = damage_notice(id, bounds, before, after);
    if (!notice.count) return;

    Window root, parent, *children = NULL;
    unsigned int n = 0;
    if (depth < MAX_EDITOR_DAMAGE_DEPTH &&
        XQueryTree(state.dpy, id, &root, &parent, &children, &n)) {
        for (unsigned int i = 0; i < n && *budget; ++i)
            collect_editor_damage(children[i], before, after, notices,
                                  used, budget, depth+1);
    }
    if (children) XFree(children);
    notices[(*used)++] = notice;
}

static void send_damage(Notice *notice)
{
    XserverRegion region = XFixesCreateRegion(state.dpy, notice->rs, notice->count);
    if (region) {
        XDamageAdd(state.dpy, notice->id, region);
        XFixesDestroyRegion(state.dpy, region);
    }
}

/* A native scrollbar may paint asynchronously after the helper's
 * geometry acknowledgement. Give the compositor one final owner-scene
 * damage notification after the transition events have drained. Coalesce
 * to one bounded repair, only for a clip intersecting native descendants.
 * No recurring polling, repaint retries or foreign drawable writes. */
static void repair_owner_if_due(void)
{
    if (!state.repair_due || monotonic_ms() < state.repair_due) return;
    Box bounds = state.repair_bounds;
    Window owner = state.repair_owner;
    state.repair_due = 0;
    if (!state.surface_mapped ||
        XGetSelectionOwner(state.dpy, state.cm_atom) != state.cm_owner)
        return;
    Snapshot current;
    if (!snapshot(&current)) { sync_ok(); return; }
    const Ancestor *top = &current.chain[current.count-1];
    if (top->id != owner) return;
    Notice notice = damage_notice(owner,
        (Box){top->x, top->y, top->width, top->height}, bounds, (Box){0});
    if (notice.count) send_damage(&notice);
    sync_ok();
}

static void damage_transition(Box before, Box after)
{
    if (!state.cm_owner ||
        XGetSelectionOwner(state.dpy, state.cm_atom) != state.cm_owner)
        return;

    Notice editor[MAX_EDITOR_DAMAGE_NODES];
    unsigned int editor_used = 0, budget = MAX_EDITOR_DAMAGE_NODES;
    collect_editor_damage(state.parent, before, after, editor,
                          &editor_used, &budget, 0);

    Window root, parent, *children = NULL;
    unsigned int n = 0;
    if (!XQueryTree(state.dpy, state.root, &root, &parent, &children, &n)) {
        sync_ok();
        return;
    }
    Notice *notices = n ? calloc(n, sizeof(*notices)) : NULL;
    unsigned int used = 0;
    Window owner = state.snapshot.count ? state.snapshot.chain[state.snapshot.count-1].id : None;
    Notice owner_notice = {0};
    if (n && !notices) { XFree(children); sync_ok(); return; }
    for (unsigned int i = 0; i < n; ++i) {
        XWindowAttributes attrs;
        if (!XGetWindowAttributes(state.dpy, children[i], &attrs) ||
            attrs.class != InputOutput || attrs.map_state != IsViewable ||
            children[i] == state.surface || overlay_owner(children[i], &attrs))
            continue;
        Box b = {attrs.x+attrs.border_width, attrs.y+attrs.border_width,
                 attrs.width, attrs.height};
        Notice notice = damage_notice(children[i], b, before, after);
        if (notice.id == owner) owner_notice = notice;
        else if (notice.count) notices[used++] = notice;
    }
    if (children) XFree(children);
    for (unsigned int i = 0; i < editor_used; ++i)
        send_damage(&editor[i]);
    for (unsigned int i = 0; i < used; ++i)
        send_damage(&notices[i]);
    free(notices);
    if (owner_notice.count) send_damage(&owner_notice);
    /* The normal map/resize/draw already supplies real overlay damage.
       Repair only the underlying owner once more if a native child
       intersects the transition. Never schedule a hidden surface. */
    if (state.surface_mapped && editor_used > 1 && owner_notice.count) {
        Box bounds = union_box(before, after);
        if (state.repair_due && state.repair_owner == owner)
            bounds = union_box(state.repair_bounds, bounds);
        int64_t now = monotonic_ms();
        if (now) {
            state.repair_bounds = bounds;
            state.repair_owner = owner;
            state.repair_due = now + 75;
        }
    } else {
        state.repair_due = 0;
    }
    /* A window can disappear between collection and notification.
       Best-effort damage is confined to the helper's X connection. */
    sync_ok();
}

/* A temporarily invisible drawing retains its native window and empty
 * input shape. Unlike destruction, unmapping does not introduce a
 * different root sibling when the endpoints become visible again. */
static bool hide_surface(void)
{
    state.repair_due = 0;
    if (!state.surface || !state.surface_mapped) return true;
    Box old = surface_box(&state.snapshot);
    XUnmapWindow(state.dpy, state.surface);
    if (!sync_ok()) return false;
    state.surface_mapped = false;
    damage_transition(old, (Box){0});
    return true;
}

static void destroy_surface(void)
{
    state.repair_due = 0;
    if (!state.surface) return;
    bool mapped = state.surface_mapped;
    Box old = surface_box(&state.snapshot);
    XDestroyWindow(state.dpy, state.surface);
    state.surface = None;
    state.surface_mapped = false;
    sync_ok();
    if (mapped) damage_transition(old, (Box){0});
}

/* The inner window is not generally a root child.  Walk the reparenting
 * WM's ancestor chain and translate the same inner origin into root space.
 * No geometry is inferred from frame titles or decorations. */
static bool snapshot(Snapshot *out)
{
    memset(out, 0, sizeof(*out));
    Window current = state.parent;
    for (int i = 0; i < MAX_CHAIN; ++i) {
        XWindowAttributes attrs;
        Window root, parent, unused, *children = NULL;
        unsigned int nchildren = 0;
        int x, y;
        if (!current || current == state.root ||
            !XGetWindowAttributes(state.dpy, current, &attrs) ||
            attrs.map_state != IsViewable ||
            !XTranslateCoordinates(state.dpy, current, state.root, 0, 0,
                                  &x, &y, &unused))
            return false;
        out->chain[i] = (Ancestor){current, x, y, attrs.width, attrs.height};
        out->count = i+1;
        if (!XQueryTree(state.dpy, current, &root, &parent, &children, &nchildren))
            return false;
        if (children) XFree(children);
        if (root != state.root || !parent) return false;
        if (parent == root) return sync_ok();
        current = parent;
    }
    return false;
}

static bool same_sizes(const Snapshot *a, const Snapshot *b)
{
    if (a->count != b->count) return false;
    for (int i = 0; i < a->count; ++i)
        if (a->chain[i].id != b->chain[i].id ||
            a->chain[i].width != b->chain[i].width ||
            a->chain[i].height != b->chain[i].height ||
            a->chain[i].x-a->chain[0].x != b->chain[i].x-b->chain[0].x ||
            a->chain[i].y-a->chain[0].y != b->chain[i].y-b->chain[0].y)
            return false;
    return true;
}

static bool contains(int x, int y, int w, int h, int a, int b, int c, int d)
{
    return x >= a && y >= b &&
        (int64_t)x+w <= (int64_t)a+c && (int64_t)y+h <= (int64_t)b+d;
}

static bool safe_clip(const Snapshot *s, const Draw *d)
{
    int x = s->chain[0].x+d->x, y = s->chain[0].y+d->y;
    /* Conservative: don't draw beyond any ancestor, including a shaped
       WM frame.  A region spanning multiple rectangles falls back to the
       native child rather than making an assumption about the union. */
    for (int i = 0; i < s->count; ++i) {
        const Ancestor *a = &s->chain[i];
        if (!contains(x, y, d->width, d->height, a->x, a->y, a->width, a->height))
            return false;
        Bool shaped, clipped;
        int bx, by, cx, cy;
        unsigned int bw, bh, cw, ch;
        if (!XShapeQueryExtents(state.dpy, a->id, &shaped, &bx, &by, &bw, &bh,
                               &clipped, &cx, &cy, &cw, &ch))
            return false;
        if (shaped) {
            int count = 0, order;
            XRectangle *rs = XShapeGetRectangles(state.dpy, a->id, ShapeBounding,
                                                 &count, &order);
            bool fits = false;
            for (int j = 0; rs && j < count; ++j)
                if (contains(x, y, d->width, d->height, a->x+rs[j].x,
                             a->y+rs[j].y, rs[j].width, rs[j].height))
                    fits = true;
            if (rs) XFree(rs);
            if (!fits) return false;
        }
    }
    return sync_ok();
}

static bool subscribe(const Snapshot *s)
{
    XSelectInput(state.dpy, state.root, StructureNotifyMask | SubstructureNotifyMask);
    for (int i = 0; i < s->count; ++i) {
        XSelectInput(state.dpy, s->chain[i].id, StructureNotifyMask);
        XShapeSelectInput(state.dpy, s->chain[i].id, ShapeNotifyMask);
    }
    return sync_ok();
}

/* Overlays of the same real WM owner occupy one contiguous stacking
 * group.  Requiring every surface to be immediately above the owner
 * makes two helpers endlessly restack each other.  Only skip tagged,
 * override-redirect, input-output siblings belonging to this owner;
 * an unrelated covering window still ends the group. */
static bool group_member(Window candidate, Window owner)
{
    XWindowAttributes attrs;
    return XGetWindowAttributes(state.dpy, candidate, &attrs) &&
        overlay_owner(candidate, &attrs) == owner;
}

static bool adjacent(Window owner)
{
    Window root, parent, *children = NULL;
    unsigned int n = 0;
    if (!XQueryTree(state.dpy, state.root, &root, &parent, &children, &n))
        return false;
    bool ok = false;
    for (unsigned int i = 0; i < n; ++i) {
        if (children[i] != owner) continue;
        for (unsigned int j = i+1; j < n; ++j) {
            if (children[j] == state.surface) { ok = true; break; }
            if (!group_member(children[j], owner)) break;
        }
        break;
    }
    if (children) XFree(children);
    return ok;
}

static bool restack(const Snapshot *s, bool force)
{
    Window owner = s->chain[s->count-1].id;
    int x = s->chain[0].x + state.draw.x;
    int y = s->chain[0].y + state.draw.y;
    bool changed = force || x != state.snapshot.chain[0].x+state.draw.x ||
        y != state.snapshot.chain[0].y+state.draw.y || !adjacent(owner);
    Box old = surface_box(&state.snapshot);
    if (changed) {
        XWindowChanges changes = {.x=x, .y=y, .sibling=owner, .stack_mode=Above};
        XConfigureWindow(state.dpy, state.surface,
                         CWX | CWY | CWSibling | CWStackMode, &changes);
    }
    if (!sync_ok()) return false;
    state.snapshot = *s;
    if (changed && state.surface_mapped)
        damage_transition(old, surface_box(s));
    return true;
}

static bool valid_snapshot(Snapshot *s)
{
    return snapshot(s) && same_sizes(s, &state.snapshot) &&
        safe_clip(s, &state.draw);
}

static bool track(void)
{
    if (!state.surface) return true;
    if (!state.surface_mapped) {
        /* A hidden surface does not need an active clip or a viewable
           frame. Retire if its actual owner has disappeared. */
        XWindowAttributes attrs;
        bool exists = XGetWindowAttributes(state.dpy, state.parent, &attrs);
        return sync_ok() && exists;
    }
    if (XGetSelectionOwner(state.dpy, state.cm_atom) != state.cm_owner) {
        fprintf(stderr, "Quiver ARGB helper: compositor changed\n");
        return false;
    }
    Snapshot s;
    if (!valid_snapshot(&s)) {
        /* The window manager can move an ancestor between the individual
           geometry queries. Relative offsets from a mixed snapshot can
           look like a resize or a clip violation. Confirm the failure
           with a coherent view of the X server before retiring.

           The ordinary event path never grabs the server. This bounded
           slow path makes only server-side queries; it does not wait on
           another client, paint, damage windows or run the event loop. */
        XGrabServer(state.dpy);
        sync_ok(); /* Discard errors belonging to the failed observation. */
        bool valid = XGetSelectionOwner(state.dpy, state.cm_atom) == state.cm_owner &&
            valid_snapshot(&s);
        XUngrabServer(state.dpy);
        XFlush(state.dpy);
        if (!valid) {
            fprintf(stderr, "Quiver ARGB helper: owner geometry invalidated\n");
            return false;
        }
    }
    if (!restack(&s, false)) {
        fprintf(stderr, "Quiver ARGB helper: restack failed\n");
        return false;
    }
    return true;
}

static bool init_visual(void)
{
    XVisualInfo pattern = {.screen=state.screen, .depth=32, .class=TrueColor};
    int n = 0;
    XVisualInfo *visuals = XGetVisualInfo(state.dpy,
                                         VisualScreenMask | VisualDepthMask | VisualClassMask,
                                         &pattern, &n);
    for (int i = 0; visuals && i < n; ++i) {
        XRenderPictFormat *fmt = XRenderFindVisualFormat(state.dpy, visuals[i].visual);
        if (fmt && fmt->type == PictTypeDirect && fmt->depth == 32 &&
            fmt->direct.red == 16 && fmt->direct.redMask == 255 &&
            fmt->direct.green == 8 && fmt->direct.greenMask == 255 &&
            fmt->direct.blue == 0 && fmt->direct.blueMask == 255 &&
            fmt->direct.alpha == 24 && fmt->direct.alphaMask == 255) {
            state.visual = visuals[i].visual;
            break;
        }
    }
    if (visuals) XFree(visuals);
    if (!state.visual) return false;
    state.colormap = XCreateColormap(state.dpy, state.root, state.visual, AllocNone);
    return state.colormap && sync_ok();
}

/* Same tangent and chevron limits as the existing X11 child. */
static void curve(cairo_t *cr, const double *p, double height, bool flip, double width)
{
    double a[8];
    memcpy(a, p, sizeof(a));
    if (flip) for (int i = 1; i < 8; i += 2) a[i] = height-a[i];
    cairo_move_to(cr, a[0], a[1]);
    cairo_curve_to(cr, a[2], a[3], a[4], a[5], a[6], a[7]);
    double dx=a[6]-a[4], dy=a[7]-a[5];
    double len=hypot(dx,dy), chord=hypot(a[6]-a[0],a[7]-a[1]);
    double back=fmin(fmax(5.,fmin(12.,4.5*width)),fmin(.8*len,.55*chord));
    if (back < 2.) return;
    dx/=len; dy/=len;
    double spread=.45*back;
    cairo_move_to(cr,a[6]-back*dx-spread*dy,a[7]-back*dy+spread*dx);
    cairo_line_to(cr,a[6],a[7]);
    cairo_line_to(cr,a[6]-back*dx+spread*dy,a[7]-back*dy-spread*dx);
}

static Pixmap rasterize(const Draw *d)
{
    cairo_surface_t *image = cairo_image_surface_create(CAIRO_FORMAT_ARGB32,
                                                        d->width, d->height);
    cairo_t *cr = cairo_create(image);
    cairo_set_operator(cr, CAIRO_OPERATOR_CLEAR);
    cairo_paint(cr);
    cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
    if (state.binary)
        cairo_set_source_rgba(cr, 1, 1, 1, 1);
    else
        cairo_set_source_rgba(cr,d->style[0],d->style[1],d->style[2],d->style[3]);
    cairo_set_line_width(cr,d->style[4]);
    cairo_set_line_cap(cr,CAIRO_LINE_CAP_ROUND);
    cairo_set_line_join(cr,CAIRO_LINE_JOIN_ROUND);
    for (int i=0;i<d->n;++i) curve(cr,d->curves[i],d->height,d->flip,d->style[4]);
    cairo_stroke(cr);
    bool ok = cairo_status(cr)==CAIRO_STATUS_SUCCESS;
    cairo_destroy(cr);
    cairo_surface_flush(image);
    Pixmap pixmap=None;
    if (ok && cairo_surface_status(image)==CAIRO_STATUS_SUCCESS) {
        if (state.binary) {
            /* Preserve the shaped child's binary coverage threshold and
               solid color for every nonzero opacity. Use an independently
               composited root sibling so parent paints cannot blacken
               the stroke. Every output pixel has alpha zero or 255. */
            uint32_t pixel = UINT32_C(0xff000000) |
                ((uint32_t)llround(d->style[0] * 255) << 16) |
                ((uint32_t)llround(d->style[1] * 255) << 8) |
                (uint32_t)llround(d->style[2] * 255);
            unsigned char *data = cairo_image_surface_get_data(image);
            int stride = cairo_image_surface_get_stride(image);
            for (int y=0; y<d->height; ++y) {
                uint32_t *row = (uint32_t *)(data + (size_t)y * (size_t)stride);
                for (int x=0; x<d->width; ++x)
                    row[x] = (row[x] >> 24) >= 96 ? pixel : 0;
            }
            cairo_surface_mark_dirty(image);
        }
        XImage *xi=XCreateImage(state.dpy,state.visual,32,ZPixmap,0,
                        (char*)cairo_image_surface_get_data(image),d->width,d->height,
                        32,cairo_image_surface_get_stride(image));
        if (xi) {
            uint32_t endian=1;
            xi->byte_order=*(unsigned char*)&endian ? LSBFirst : MSBFirst;
            if (xi->bits_per_pixel==32) {
                pixmap=XCreatePixmap(state.dpy,state.root,d->width,d->height,32);
                GC gc=XCreateGC(state.dpy,pixmap,0,NULL);
                XPutImage(state.dpy,pixmap,gc,xi,0,0,0,0,d->width,d->height);
                XFreeGC(state.dpy,gc);
            }
            xi->data=NULL; /* Cairo owns these bytes. */
            XDestroyImage(xi);
        }
    }
    cairo_surface_destroy(image);
    if (!sync_ok()) {
        if (pixmap) XFreePixmap(state.dpy,pixmap);
        return None;
    }
    return pixmap;
}

static bool draw_surface(const Draw *d)
{
    Snapshot s;
    if (!snapshot(&s) || !safe_clip(&s,d) ||
        XGetSelectionOwner(state.dpy,state.cm_atom)!=state.cm_owner ||
        !subscribe(&s))
        return false;
    Pixmap pixmap=rasterize(d);
    if (!pixmap) return false;
    /* Replacing a mapped root sibling on every paint causes unnecessary
       compositor pixmap/stacking invalidation. In particular, shrinking
       a spanning clip under Picom/XRender can blacken an exposed native
       scrollbar even when the new arrow pixels are correct.

       Keep the existing surface and empty input shape for a live update.
       Change its background before resizing, clear only our own drawable,
       and notify damage over the old and new bounds after the update.
       Hide unmaps the surface without discarding its identity.
       Explicit retirement and connection loss still destroy it. */
    if (state.surface) {
        bool was_mapped = state.surface_mapped;
        Box previous = surface_box(&state.snapshot);
        Box old = was_mapped ? previous : (Box){0};
        Window owner = s.chain[s.count-1].id;
        XSetWindowBackgroundPixmap(state.dpy, state.surface, pixmap);
        XFreePixmap(state.dpy, pixmap);
        if (s.chain[0].x+d->x != previous.x ||
            s.chain[0].y+d->y != previous.y ||
            d->width != previous.width || d->height != previous.height)
            XMoveResizeWindow(state.dpy, state.surface,
                              s.chain[0].x+d->x, s.chain[0].y+d->y,
                              d->width, d->height);
        if (owner != state.snapshot.chain[state.snapshot.count-1].id)
            XChangeProperty(state.dpy, state.surface, state.group_atom,
                            XA_WINDOW, 32, PropModeReplace,
                            (unsigned char *)&owner, 1);
        XClearWindow(state.dpy, state.surface);
        if (!sync_ok()) return false;
        state.draw=*d;
        state.snapshot=s;
        if (!restack(&s,false)) return false;
        if (!was_mapped) {
            XMapWindow(state.dpy, state.surface);
            if (!sync_ok()) return false;
            state.surface_mapped = true;
            /* Mapping need not change stacking. Avoid forcing another
               ConfigureWindow across an already-correct sibling group. */
            if (!restack(&s,false)) return false;
        }
        damage_transition(old, surface_box(&s));
        printf("drawn %lu %lu %d %d\n",d->serial,state.surface,s.chain[0].x,s.chain[0].y);
        fflush(stdout);
        return true;
    }
    destroy_surface();
    state.draw=*d;
    XSetWindowAttributes attrs={
        .background_pixmap=pixmap,.border_pixel=0,.colormap=state.colormap,
        .override_redirect=True,.event_mask=0
    };
    state.surface=XCreateWindow(state.dpy,state.root,s.chain[0].x+d->x,
                      s.chain[0].y+d->y,d->width,d->height,0,32,InputOutput,
                      state.visual,CWBackPixmap|CWBorderPixel|CWColormap|
                      CWOverrideRedirect|CWEventMask,&attrs);
    XFreePixmap(state.dpy,pixmap);
    XStoreName(state.dpy,state.surface,
               state.binary ? "Quiver binary overlay" : "Quiver ARGB overlay");
    Window group_owner = s.chain[s.count-1].id;
    XChangeProperty(state.dpy, state.surface, state.group_atom, XA_WINDOW, 32,
                    PropModeReplace, (unsigned char *)&group_owner, 1);
    XShapeCombineRectangles(state.dpy,state.surface,ShapeInput,0,0,NULL,0,
                            ShapeSet,Unsorted);
    int count=-1,order;
    XRectangle *rs=XShapeGetRectangles(state.dpy,state.surface,ShapeInput,&count,&order);
    if (rs) XFree(rs);
    if (count!=0 || !sync_ok()) return false;
    /* Configure before mapping; never deliberately raise above all root
       windows.  The event loop corrects actual WM restacks independently. */
    if (!restack(&s,true)) return false;
    XMapWindow(state.dpy,state.surface);
    if (!sync_ok()) return false;
    state.surface_mapped = true;
    if (!restack(&s,false)) return false;
    damage_transition((Box){0}, surface_box(&s));
    printf("drawn %lu %lu %d %d\n",d->serial,state.surface,s.chain[0].x,s.chain[0].y);
    fflush(stdout);
    return true;
}

static bool parse_number(char **p, double *out)
{
    char *end;
    errno=0;
    double n=strtod(*p,&end);
    if (end==*p || errno || !isfinite(n)) return false;
    *p=end; *out=n;
    return true;
}

static bool parse_uint(char **p, unsigned long max, unsigned long *out)
{
    double d;
    if (!parse_number(p,&d) || d<0 || d>(double)max || floor(d)!=d) return false;
    *out=(unsigned long)d;
    return true;
}

static bool command(char *line)
{
    unsigned long seq;
    char *p=line+1;
    if (!parse_uint(&p,UINT_MAX,&seq)) return false;
    if (*line=='H') {
        if (*p) return false;
        if (!hide_surface()) return false;
        printf("hidden %lu\n",seq); fflush(stdout);
        return true;
    }
    if (*line!='D') return false;
    Draw d={.serial=seq};
    unsigned long x,y,w,h,flip,n;
    if (!parse_uint(&p,INT16_MAX,&x) || !parse_uint(&p,INT16_MAX,&y) ||
        !parse_uint(&p,MAX_DIM,&w) || !parse_uint(&p,MAX_DIM,&h) ||
        !w || !h || w*h>MAX_PIXELS) return false;
    d.x=(int)x; d.y=(int)y; d.width=(int)w; d.height=(int)h;
    for (int i=0;i<5;++i) {
        if (!parse_number(&p,&d.style[i]) || d.style[i]<0 ||
            d.style[i]>(i==4?20:1)) return false;
    }
    if (d.style[4]<=0 || !parse_uint(&p,1,&flip) || !parse_uint(&p,MAX_CURVES,&n))
        return false;
    d.flip=flip; d.n=(int)n;
    for (int i=0;i<d.n;++i)
        for (int j=0;j<8;++j)
            if (!parse_number(&p,&d.curves[i][j]) ||
                fabs(d.curves[i][j])>4*MAX_DIM) return false;
    if (*p) return false;
    if (!n || d.style[3]==0) {
        if (!hide_surface()) return false;
        printf("hidden %lu\n",seq); fflush(stdout);
        return true;
    }
    return draw_surface(&d);
}

int main(int argc, char **argv)
{
    if (argc != 3 && (argc != 4 || strcmp(argv[3], "--binary") != 0))
        return 2;
    state.binary = argc == 4;
    char *end=NULL;
    errno=0;
    unsigned long id=strtoul(argv[2],&end,10);
    if (errno || !id || id>UINT32_MAX || !end || *end) return 2;
    state.parent=(Window)id;
    XSetErrorHandler(error_handler);
    state.dpy=XOpenDisplay(*argv[1]?argv[1]:NULL);
    if (!state.dpy) return 1;
    int result=1;
    XWindowAttributes parent_attrs;
    if (!XGetWindowAttributes(state.dpy,state.parent,&parent_attrs)) goto done;
    state.root=parent_attrs.root;
    state.screen=XScreenNumberOfScreen(parent_attrs.screen);
    int event,error,major,minor;
    if (!XShapeQueryExtension(state.dpy,&event,&error) ||
        !XShapeQueryVersion(state.dpy,&major,&minor) ||
        major<1 || (major==1 && minor<1) ||
        !XFixesQueryExtension(state.dpy,&event,&error) ||
        !XFixesQueryVersion(state.dpy,&major,&minor) || major<2 ||
        !XRenderQueryExtension(state.dpy,&event,&error) ||
        !XDamageQueryExtension(state.dpy,&event,&error) ||
        !XDamageQueryVersion(state.dpy,&major,&minor) ||
        major < 1 || (major == 1 && minor < 1))
        goto done;
    char atom[64];
    snprintf(atom,sizeof(atom),"_NET_WM_CM_S%d",state.screen);
    state.cm_atom=XInternAtom(state.dpy,atom,False);
    state.group_atom=XInternAtom(state.dpy,"_QUIVER_X11_OVERLAY_OWNER",False);
    state.cm_owner=XGetSelectionOwner(state.dpy,state.cm_atom);
    if (!state.cm_owner || !init_visual()) goto done;
    XFixesSelectSelectionInput(state.dpy,state.root,state.cm_atom,
        XFixesSetSelectionOwnerNotifyMask|XFixesSelectionWindowDestroyNotifyMask|
        XFixesSelectionClientCloseNotifyMask);
    if (!sync_ok()) goto done;
    int flags=fcntl(STDIN_FILENO,F_GETFL);
    if (flags<0 || fcntl(STDIN_FILENO,F_SETFL,flags|O_NONBLOCK)<0) goto done;
    char line[MAX_LINE];
    size_t used=0;
    puts("ready"); fflush(stdout);
    for (;;) {
        /* XSync and queries can already have queued events in Xlib. */
        bool events=false;
        while (XPending(state.dpy)) {
            XEvent ev; XNextEvent(state.dpy,&ev); events=true;
        }
        if (events && !track()) break;
        repair_owner_if_due();
        struct pollfd fds[]={{STDIN_FILENO,POLLIN,0},
                              {ConnectionNumber(state.dpy),POLLIN,0}};
        int timeout=events?0:250;
        if (state.repair_due) {
            int64_t remaining=state.repair_due-monotonic_ms();
            if (remaining<0) remaining=0;
            if (remaining<timeout) timeout=(int)remaining;
        }
        int r=poll(fds,2,timeout);
        if (r<0) { if(errno==EINTR) continue; break; }
        if (fds[0].revents&(POLLERR|POLLHUP|POLLNVAL)) { result=0; break; }
        if (fds[1].revents&(POLLERR|POLLHUP|POLLNVAL)) break;
        if (fds[0].revents&POLLIN) {
            char data[8192];
            ssize_t nread=read(STDIN_FILENO,data,sizeof(data));
            if (!nread) { result=0; break; }
            if (nread<0) { if(errno==EINTR||errno==EAGAIN) continue; break; }
            for (ssize_t i=0;i<nread;++i) {
                if (data[i]=='\n') {
                    line[used]=0;
                    if (!used || !command(line)) goto done;
                    used=0;
                } else {
                    if (used==sizeof(line)-1 || !data[i]) goto done;
                    line[used++]=data[i];
                }
            }
        }
        /* Bounded periodic recheck covers queued/lost notifications;
           normal changes are driven by X11 events, not an editor timer. */
        if (!track()) break;
        if (XGetSelectionOwner(state.dpy,state.cm_atom)!=state.cm_owner) break;
        repair_owner_if_due();
    }
done:
    destroy_surface();
    XCloseDisplay(state.dpy);
    if (result) fprintf(stderr,"Quiver ARGB helper: surface unavailable or invalidated\n");
    return result;
}
