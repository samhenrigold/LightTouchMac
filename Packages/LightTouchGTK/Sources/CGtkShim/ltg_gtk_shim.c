#include "ltg_gtk_shim.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    ltg_activate_cb cb;
    void *user_data;
} ActivateClosure;

static void on_activate(GtkApplication *app, gpointer data) {
    ActivateClosure *c = (ActivateClosure *)data;
    c->cb(app, c->user_data);
}

void ltg_connect_activate(GtkApplication *app, ltg_activate_cb cb, void *user_data) {
    ActivateClosure *c = (ActivateClosure *)malloc(sizeof(ActivateClosure));
    c->cb = cb;
    c->user_data = user_data;
    g_signal_connect_data(app, "activate", G_CALLBACK(on_activate), c, (GClosureNotify)free, 0);
}

typedef struct {
    ltg_clicked_cb cb;
    void *user_data;
} ClickedClosure;

static void on_clicked(GtkButton *btn, gpointer data) {
    (void)btn;
    ClickedClosure *c = (ClickedClosure *)data;
    c->cb(c->user_data);
}

void ltg_connect_clicked(GtkWidget *button, ltg_clicked_cb cb, void *user_data) {
    ClickedClosure *c = (ClickedClosure *)malloc(sizeof(ClickedClosure));
    c->cb = cb;
    c->user_data = user_data;
    g_signal_connect_data(button, "clicked", G_CALLBACK(on_clicked), c, (GClosureNotify)free, 0);
}

typedef struct {
    ltg_bool_cb cb;
    void *user_data;
} BoolClosure;

static void on_switch_active(GObject *obj, GParamSpec *pspec, gpointer data) {
    (void)pspec;
    BoolClosure *c = (BoolClosure *)data;
    gboolean active = gtk_switch_get_active(GTK_SWITCH(obj));
    c->cb(active ? 1 : 0, c->user_data);
}

void ltg_connect_switch(GtkWidget *sw, ltg_bool_cb cb, void *user_data) {
    BoolClosure *c = (BoolClosure *)malloc(sizeof(BoolClosure));
    c->cb = cb;
    c->user_data = user_data;
    g_signal_connect_data(sw, "notify::active", G_CALLBACK(on_switch_active), c, (GClosureNotify)free, 0);
}

static void on_check_toggled(GtkCheckButton *chk, gpointer data) {
    BoolClosure *c = (BoolClosure *)data;
    c->cb(gtk_check_button_get_active(chk) ? 1 : 0, c->user_data);
}

void ltg_connect_check(GtkWidget *chk, ltg_bool_cb cb, void *user_data) {
    BoolClosure *c = (BoolClosure *)malloc(sizeof(BoolClosure));
    c->cb = cb;
    c->user_data = user_data;
    g_signal_connect_data(chk, "toggled", G_CALLBACK(on_check_toggled), c, (GClosureNotify)free, 0);
}

typedef struct {
    ltg_double_cb cb;
    void *user_data;
} DoubleClosure;

static void on_scale_changed(GtkRange *range, gpointer data) {
    DoubleClosure *c = (DoubleClosure *)data;
    c->cb(gtk_range_get_value(range), c->user_data);
}

void ltg_connect_scale(GtkWidget *scale, ltg_double_cb cb, void *user_data) {
    DoubleClosure *c = (DoubleClosure *)malloc(sizeof(DoubleClosure));
    c->cb = cb;
    c->user_data = user_data;
    g_signal_connect_data(scale, "value-changed", G_CALLBACK(on_scale_changed), c, (GClosureNotify)free, 0);
}

typedef struct {
    ltg_str_cb cb;
    void *user_data;
} StrClosure;

static void on_entry_activate(GtkEntry *entry, gpointer data) {
    StrClosure *c = (StrClosure *)data;
    const char *txt = gtk_editable_get_text(GTK_EDITABLE(entry));
    c->cb(txt ? txt : "", c->user_data);
}

void ltg_connect_entry_activate(GtkWidget *entry, ltg_str_cb cb, void *user_data) {
    StrClosure *c = (StrClosure *)malloc(sizeof(StrClosure));
    c->cb = cb;
    c->user_data = user_data;
    g_signal_connect_data(entry, "activate", G_CALLBACK(on_entry_activate), c, (GClosureNotify)free, 0);
}

typedef struct {
    ltg_idle_cb cb;
    void *user_data;
} IdleClosure;

static gboolean on_idle(gpointer data) {
    IdleClosure *c = (IdleClosure *)data;
    ltg_idle_cb cb = c->cb;
    void *ud = c->user_data;
    free(c);
    cb(ud);
    return G_SOURCE_REMOVE;
}

void ltg_schedule_idle(ltg_idle_cb cb, void *user_data) {
    IdleClosure *c = (IdleClosure *)malloc(sizeof(IdleClosure));
    c->cb = cb;
    c->user_data = user_data;
    g_idle_add(on_idle, c);
}

typedef struct {
    ltg_timer_cb cb;
    void *user_data;
} TimerClosure;

static gboolean on_timer(gpointer data) {
    TimerClosure *c = (TimerClosure *)data;
    if (c->cb(c->user_data)) {
        return G_SOURCE_CONTINUE;
    }
    free(c);
    return G_SOURCE_REMOVE;
}

unsigned int ltg_add_timer_ms(unsigned int interval_ms, ltg_timer_cb cb, void *user_data) {
    TimerClosure *c = (TimerClosure *)malloc(sizeof(TimerClosure));
    c->cb = cb;
    c->user_data = user_data;
    return (unsigned int)g_timeout_add(interval_ms, on_timer, c);
}

typedef struct {
    ltg_touch_cb cb;
    void *user_data;
    GtkWidget *widget;
    double start_x;
    double start_y;
} TouchClosure;

static void on_drag_begin(GtkGestureDrag *g, gdouble x, gdouble y, gpointer data) {
    (void)g;
    TouchClosure *c = (TouchClosure *)data;
    c->start_x = x;
    c->start_y = y;
    double w = (double)gtk_widget_get_width(c->widget);
    double h = (double)gtk_widget_get_height(c->widget);
    c->cb(0, x, y, w, h, c->user_data);
}

static void on_drag_update(GtkGestureDrag *g, gdouble ox, gdouble oy, gpointer data) {
    (void)g;
    TouchClosure *c = (TouchClosure *)data;
    double w = (double)gtk_widget_get_width(c->widget);
    double h = (double)gtk_widget_get_height(c->widget);
    c->cb(1, c->start_x + ox, c->start_y + oy, w, h, c->user_data);
}

static void on_drag_end(GtkGestureDrag *g, gdouble ox, gdouble oy, gpointer data) {
    (void)g;
    TouchClosure *c = (TouchClosure *)data;
    double w = (double)gtk_widget_get_width(c->widget);
    double h = (double)gtk_widget_get_height(c->widget);
    c->cb(2, c->start_x + ox, c->start_y + oy, w, h, c->user_data);
}

void ltg_attach_touch(GtkWidget *widget, ltg_touch_cb cb, void *user_data) {
    GtkGesture *drag = gtk_gesture_drag_new();
    TouchClosure *c = (TouchClosure *)malloc(sizeof(TouchClosure));
    c->cb = cb;
    c->user_data = user_data;
    c->widget = widget;
    c->start_x = 0;
    c->start_y = 0;
    g_signal_connect(drag, "drag-begin", G_CALLBACK(on_drag_begin), c);
    g_signal_connect(drag, "drag-update", G_CALLBACK(on_drag_update), c);
    g_signal_connect_data(drag, "drag-end", G_CALLBACK(on_drag_end), c, (GClosureNotify)free, 0);
    gtk_widget_add_controller(widget, GTK_EVENT_CONTROLLER(drag));
}

typedef struct {
    ltg_key_cb cb;
    void *user_data;
} KeyClosure;

static gboolean on_key_pressed(GtkEventControllerKey *ctrl, guint keyval, guint keycode, GdkModifierType state,
                               gpointer data) {
    (void)ctrl;
    KeyClosure *c = (KeyClosure *)data;
    return c->cb(keyval, keycode, (unsigned int)state, 1, c->user_data) ? TRUE : FALSE;
}

static void on_key_released(GtkEventControllerKey *ctrl, guint keyval, guint keycode, GdkModifierType state,
                            gpointer data) {
    (void)ctrl;
    KeyClosure *c = (KeyClosure *)data;
    c->cb(keyval, keycode, (unsigned int)state, 0, c->user_data);
}

void ltg_attach_key(GtkWidget *widget, ltg_key_cb cb, void *user_data) {
    GtkEventController *key = gtk_event_controller_key_new();
    KeyClosure *c = (KeyClosure *)malloc(sizeof(KeyClosure));
    c->cb = cb;
    c->user_data = user_data;
    g_signal_connect(key, "key-pressed", G_CALLBACK(on_key_pressed), c);
    g_signal_connect_data(key, "key-released", G_CALLBACK(on_key_released), c, (GClosureNotify)free, 0);
    gtk_widget_add_controller(widget, key);
}

static GdkTexture *texture_from_bgra_rotated(const uint8_t *bgra, int width, int height, int rot_steps) {
    int r = ((rot_steps % 4) + 4) % 4;
    if (r == 0) {
        size_t stride = (size_t)width * 4;
        size_t size = stride * (size_t)height;
        GBytes *bytes = g_bytes_new(bgra, size);
        GdkTexture *tex = gdk_memory_texture_new(width, height, GDK_MEMORY_B8G8R8X8, bytes, stride);
        g_bytes_unref(bytes);
        return tex;
    }
    int out_w = (r % 2 == 1) ? height : width;
    int out_h = (r % 2 == 1) ? width : height;
    size_t out_stride = (size_t)out_w * 4;
    uint32_t *dst = (uint32_t *)malloc(out_stride * (size_t)out_h);
    const uint32_t *src = (const uint32_t *)bgra;
    for (int y = 0; y < height; ++y) {
        for (int x = 0; x < width; ++x) {
            int dx = x, dy = y;
            if (r == 1) { /* 90 CW */
                dx = height - 1 - y;
                dy = x;
            } else if (r == 2) { /* 180 */
                dx = width - 1 - x;
                dy = height - 1 - y;
            } else { /* 270 CW */
                dx = y;
                dy = width - 1 - x;
            }
            dst[(size_t)dy * (size_t)out_w + (size_t)dx] = src[(size_t)y * (size_t)width + (size_t)x];
        }
    }
    GBytes *bytes = g_bytes_new_take(dst, out_stride * (size_t)out_h);
    GdkTexture *tex = gdk_memory_texture_new(out_w, out_h, GDK_MEMORY_B8G8R8X8, bytes, out_stride);
    g_bytes_unref(bytes);
    return tex;
}

GtkWidget *ltg_make_picture_from_bgra(const uint8_t *bgra, int width, int height) {
    GdkTexture *tex = texture_from_bgra_rotated(bgra, width, height, 0);
    GtkWidget *pic = gtk_picture_new_for_paintable(GDK_PAINTABLE(tex));
    g_object_unref(tex);
    gtk_picture_set_content_fit(GTK_PICTURE(pic), GTK_CONTENT_FIT_CONTAIN);
    return pic;
}

void ltg_picture_set_bgra(GtkWidget *picture, const uint8_t *bgra, int width, int height) {
    ltg_picture_set_bgra_rotated(picture, bgra, width, height, 0);
}

void ltg_picture_set_bgra_rotated(GtkWidget *picture, const uint8_t *bgra, int width, int height, int rot_steps) {
    GdkTexture *tex = texture_from_bgra_rotated(bgra, width, height, rot_steps);
    gtk_picture_set_paintable(GTK_PICTURE(picture), GDK_PAINTABLE(tex));
    g_object_unref(tex);
}

int ltg_save_bgra_png(const uint8_t *bgra, int width, int height, int rot_steps, const char *path) {
    if (!bgra || width <= 0 || height <= 0 || !path)
        return 0;
    GdkTexture *tex = texture_from_bgra_rotated(bgra, width, height, rot_steps);
    gboolean ok = gdk_texture_save_to_png(tex, path);
    g_object_unref(tex);
    return ok ? 1 : 0;
}

void ltg_header_bar_set_title(GtkWidget *bar, const char *title, const char *subtitle) {
    GtkWidget *tw = adw_window_title_new(title, subtitle);
    adw_header_bar_set_title_widget(ADW_HEADER_BAR(bar), tw);
}

void ltg_header_bar_pack_start(GtkWidget *bar, GtkWidget *child) {
    adw_header_bar_pack_start(ADW_HEADER_BAR(bar), child);
}

void ltg_header_bar_pack_end(GtkWidget *bar, GtkWidget *child) { adw_header_bar_pack_end(ADW_HEADER_BAR(bar), child); }

void ltg_add_css_class(GtkWidget *widget, const char *cls) { gtk_widget_add_css_class(widget, cls); }
void ltg_remove_css_class(GtkWidget *widget, const char *cls) { gtk_widget_remove_css_class(widget, cls); }

void ltg_load_css(const char *css) {
    GtkCssProvider *provider = gtk_css_provider_new();
    gtk_css_provider_load_from_string(provider, css);
    gtk_style_context_add_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(provider),
                                               GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    g_object_unref(provider);
}

void ltg_window_set_content(GtkWidget *win, GtkWidget *content) {
    adw_application_window_set_content(ADW_APPLICATION_WINDOW(win), content);
}

void ltg_clipboard_set_text(GtkWidget *widget, const char *text) {
    if (!widget || !text)
        return;
    GdkDisplay *display = gtk_widget_get_display(widget);
    if (!display)
        return;
    GdkClipboard *cb = gdk_display_get_clipboard(display);
    if (cb)
        gdk_clipboard_set_text(cb, text);
}

int ltg_save_widget_png(GtkWidget *widget, const char *path) {
    GtkRoot *root = gtk_widget_get_root(widget);
    if (root && GTK_IS_WIDGET(root)) {
        widget = GTK_WIDGET(root);
    }
    int w = gtk_widget_get_width(widget);
    int h = gtk_widget_get_height(widget);
    if (w <= 0 || h <= 0) {
        fprintf(stderr, "ltg_save_widget_png: invalid size %dx%d\n", w, h);
        return 0;
    }
    GdkPaintable *paintable = gtk_widget_paintable_new(widget);
    GtkSnapshot *snapshot = gtk_snapshot_new();
    gdk_paintable_snapshot(paintable, snapshot, (double)w, (double)h);
    GskRenderNode *node = gtk_snapshot_free_to_node(snapshot);
    g_object_unref(paintable);
    if (!node) {
        fprintf(stderr, "ltg_save_widget_png: null render node\n");
        return 0;
    }
    GskRenderer *renderer = gsk_cairo_renderer_new();
    if (!gsk_renderer_realize_for_display(renderer, gtk_widget_get_display(widget), NULL)) {
        fprintf(stderr, "ltg_save_widget_png: realize failed\n");
        gsk_render_node_unref(node);
        g_object_unref(renderer);
        return 0;
    }
    graphene_rect_t viewport = GRAPHENE_RECT_INIT(0.0f, 0.0f, (float)w, (float)h);
    GdkTexture *tex = gsk_renderer_render_texture(renderer, node, &viewport);
    gboolean ok = gdk_texture_save_to_png(tex, path);
    if (!ok) {
        fprintf(stderr, "ltg_save_widget_png: save_to_png failed for %s (%dx%d)\n", path, w, h);
    }
    g_object_unref(tex);
    gsk_renderer_unrealize(renderer);
    g_object_unref(renderer);
    gsk_render_node_unref(node);
    return ok ? 1 : 0;
}

void ltg_clear_box(GtkWidget *box) {
    if (!box)
        return;
    GtkWidget *child = gtk_widget_get_first_child(box);
    while (child) {
        GtkWidget *next = gtk_widget_get_next_sibling(child);
        gtk_box_remove(GTK_BOX(box), child);
        child = next;
    }
}

void ltg_label_set_text(GtkWidget *label, const char *text) { gtk_label_set_text(GTK_LABEL(label), text ? text : ""); }
void ltg_label_set_wrap(GtkWidget *label, int wrap) { gtk_label_set_wrap(GTK_LABEL(label), wrap ? TRUE : FALSE); }
void ltg_scrolled_set_child(GtkWidget *scrolled, GtkWidget *child) {
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scrolled), child);
}
void ltg_stack_add_named(GtkWidget *stack, GtkWidget *child, const char *name) {
    gtk_stack_add_named(GTK_STACK(stack), child, name);
}
void ltg_stack_set_visible(GtkWidget *stack, const char *name) {
    gtk_stack_set_visible_child_name(GTK_STACK(stack), name);
}
void ltg_overlay_set_child(GtkWidget *overlay, GtkWidget *child) { gtk_overlay_set_child(GTK_OVERLAY(overlay), child); }
void ltg_overlay_add_overlay(GtkWidget *overlay, GtkWidget *child) {
    gtk_overlay_add_overlay(GTK_OVERLAY(overlay), child);
}
void ltg_notebook_append(GtkWidget *nb, GtkWidget *page, GtkWidget *tab_label) {
    gtk_notebook_append_page(GTK_NOTEBOOK(nb), page, tab_label);
}
void ltg_switch_set_active(GtkWidget *sw, int active) { gtk_switch_set_active(GTK_SWITCH(sw), active ? TRUE : FALSE); }
void ltg_entry_set_placeholder(GtkWidget *entry, const char *text) {
    gtk_entry_set_placeholder_text(GTK_ENTRY(entry), text ? text : "");
}
void ltg_range_set_value(GtkWidget *range, double value) { gtk_range_set_value(GTK_RANGE(range), value); }

GtkWidget *ltg_picture_from_file(const char *path, int cover) {
    GtkWidget *pic = gtk_picture_new_for_filename(path);
    gtk_picture_set_content_fit(GTK_PICTURE(pic), cover ? GTK_CONTENT_FIT_COVER : GTK_CONTENT_FIT_CONTAIN);
    gtk_widget_set_hexpand(pic, TRUE);
    gtk_widget_set_vexpand(pic, TRUE);
    return pic;
}

void ltg_apply_color_scheme(int mode) {
    AdwStyleManager *sm = adw_style_manager_get_default();
    if (!sm)
        return;
    if (mode == 1)
        adw_style_manager_set_color_scheme(sm, ADW_COLOR_SCHEME_FORCE_LIGHT);
    else if (mode == 2)
        adw_style_manager_set_color_scheme(sm, ADW_COLOR_SCHEME_FORCE_DARK);
    else
        adw_style_manager_set_color_scheme(sm, ADW_COLOR_SCHEME_DEFAULT);
}

GtkWidget *ltg_make_viewport_overlay(void) {
    GtkWidget *ov = gtk_overlay_new();
    gtk_widget_set_hexpand(ov, TRUE);
    gtk_widget_set_vexpand(ov, TRUE);
    return ov;
}

void ltg_widget_set_visible(GtkWidget *w, int visible) {
    if (w)
        gtk_widget_set_visible(w, visible ? TRUE : FALSE);
}

void ltg_widget_set_opacity(GtkWidget *w, double opacity) {
    if (w)
        gtk_widget_set_opacity(w, opacity);
}

void ltg_center_device_picture(GtkWidget *pic) {
    if (!pic)
        return;
    gtk_widget_set_halign(pic, GTK_ALIGN_CENTER);
    gtk_widget_set_valign(pic, GTK_ALIGN_CENTER);
    gtk_widget_set_margin_top(pic, 28);
    gtk_widget_set_margin_bottom(pic, 28);
    gtk_widget_set_margin_start(pic, 28);
    gtk_widget_set_margin_end(pic, 28);
}
