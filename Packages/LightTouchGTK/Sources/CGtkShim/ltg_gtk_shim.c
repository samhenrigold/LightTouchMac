#include "ltg_gtk_shim.h"
#ifdef __linux__
#include <math.h>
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

void ltg_clipboard_set_bgra(GtkWidget *widget, const uint8_t *bgra, int width, int height) {
    if (!widget || !bgra || width <= 0 || height <= 0)
        return;
    GdkDisplay *display = gtk_widget_get_display(widget);
    if (!display)
        return;
    GdkClipboard *cb = gdk_display_get_clipboard(display);
    if (!cb)
        return;
    GdkTexture *tex = texture_from_bgra_rotated(bgra, width, height, 0);
    gdk_clipboard_set_texture(cb, tex);
    g_object_unref(tex);
}

typedef struct {
    ltg_str_cb cb;
    void *user_data;
} ClipboardReadClosure;

static void on_clipboard_read_finish(GObject *src, GAsyncResult *res, gpointer data) {
    ClipboardReadClosure *c = (ClipboardReadClosure *)data;
    char *text = gdk_clipboard_read_text_finish(GDK_CLIPBOARD(src), res, NULL);
    if (text) {
        c->cb(text, c->user_data);
        g_free(text);
    }
    free(c);
}

void ltg_clipboard_read_text(GtkWidget *widget, ltg_str_cb cb, void *user_data) {
    if (!widget || !cb)
        return;
    GdkDisplay *display = gtk_widget_get_display(widget);
    if (!display)
        return;
    GdkClipboard *clip = gdk_display_get_clipboard(display);
    if (!clip)
        return;
    ClipboardReadClosure *c = (ClipboardReadClosure *)malloc(sizeof(ClipboardReadClosure));
    c->cb = cb;
    c->user_data = user_data;
    gdk_clipboard_read_text_async(clip, NULL, on_clipboard_read_finish, c);
}

int ltg_save_widget_png(GtkWidget *widget, const char *path) {
    GtkRoot *root = widget ? gtk_widget_get_root(widget) : NULL;
    if (root && GTK_IS_WIDGET(root)) {
        widget = GTK_WIDGET(root);
    } else {
        GListModel *tops = gtk_window_get_toplevels();
        if (tops && g_list_model_get_n_items(tops) > 0) {
            GObject *first = (GObject *)g_list_model_get_item(tops, 0);
            if (first && GTK_IS_WIDGET(first)) {
                widget = GTK_WIDGET(first);
            }
            if (first)
                g_object_unref(first);
        }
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
    if (!node && GTK_WIDGET_GET_CLASS(widget) && GTK_WIDGET_GET_CLASS(widget)->snapshot) {
        GtkSnapshot *snap2 = gtk_snapshot_new();
        gboolean dark = adw_style_manager_get_dark(adw_style_manager_get_default());
        GdkRGBA bg = dark ? (GdkRGBA){0.141f, 0.141f, 0.141f, 1.0f} : (GdkRGBA){0.980f, 0.980f, 0.980f, 1.0f};
        graphene_rect_t full = GRAPHENE_RECT_INIT(0.0f, 0.0f, (float)w, (float)h);
        gtk_snapshot_append_color(snap2, &bg, &full);
        GTK_WIDGET_GET_CLASS(widget)->snapshot(widget, snap2);
        node = gtk_snapshot_free_to_node(snap2);
    }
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

/* Native GTK4 GtkFileDialog open picker */
typedef struct {
    ltg_file_cb cb;
    void *user_data;
} FilePickClosure;

static void on_file_open_finish(GObject *src, GAsyncResult *res, gpointer data) {
    FilePickClosure *c = (FilePickClosure *)data;
    GFile *file = gtk_file_dialog_open_finish(GTK_FILE_DIALOG(src), res, NULL);
    if (file) {
        char *path = g_file_get_path(file);
        if (path) {
            c->cb(path, c->user_data);
            g_free(path);
        }
        g_object_unref(file);
    }
    free(c);
}

void ltg_pick_file_open(GtkWidget *anchor, const char *title, ltg_file_cb cb, void *user_data) {
    GtkFileDialog *dlg = gtk_file_dialog_new();
    if (title)
        gtk_file_dialog_set_title(dlg, title);
    GtkWindow *win = NULL;
    if (anchor) {
        GtkRoot *root = gtk_widget_get_root(anchor);
        if (root && GTK_IS_WINDOW(root))
            win = GTK_WINDOW(root);
    }
    FilePickClosure *c = (FilePickClosure *)malloc(sizeof(FilePickClosure));
    c->cb = cb;
    c->user_data = user_data;
    gtk_file_dialog_open(dlg, win, NULL, on_file_open_finish, c);
    g_object_unref(dlg);
}

static void on_file_save_finish(GObject *src, GAsyncResult *res, gpointer data) {
    FilePickClosure *c = (FilePickClosure *)data;
    GFile *file = gtk_file_dialog_save_finish(GTK_FILE_DIALOG(src), res, NULL);
    if (file) {
        char *path = g_file_get_path(file);
        if (path) {
            c->cb(path, c->user_data);
            g_free(path);
        }
        g_object_unref(file);
    }
    free(c);
}

void ltg_pick_file_save(GtkWidget *anchor, const char *title, const char *initial_name, ltg_file_cb cb,
                        void *user_data) {
    GtkFileDialog *dlg = gtk_file_dialog_new();
    if (title)
        gtk_file_dialog_set_title(dlg, title);
    if (initial_name && initial_name[0])
        gtk_file_dialog_set_initial_name(dlg, initial_name);
    GtkWindow *win = NULL;
    if (anchor) {
        GtkRoot *root = gtk_widget_get_root(anchor);
        if (root && GTK_IS_WINDOW(root))
            win = GTK_WINDOW(root);
    }
    FilePickClosure *c = (FilePickClosure *)malloc(sizeof(FilePickClosure));
    c->cb = cb;
    c->user_data = user_data;
    gtk_file_dialog_save(dlg, win, NULL, on_file_save_finish, c);
    g_object_unref(dlg);
}

static gboolean on_window_close_req(GtkWindow *win, gpointer data) {
    (void)win;
    ClickedClosure *c = (ClickedClosure *)data;
    c->cb(c->user_data);
    return FALSE;
}

static void on_widget_realize_connect_close(GtkWidget *widget, gpointer data) {
    GtkRoot *root = gtk_widget_get_root(widget);
    if (root && GTK_IS_WINDOW(root)) {
        g_signal_connect_data(root, "close-request", G_CALLBACK(on_window_close_req), data, (GClosureNotify)free, 0);
    } else {
        free(data);
    }
}

void ltg_connect_root_close(GtkWidget *widget, ltg_clicked_cb cb, void *user_data) {
    if (!widget || !cb)
        return;
    ClickedClosure *c = (ClickedClosure *)malloc(sizeof(ClickedClosure));
    c->cb = cb;
    c->user_data = user_data;
    GtkRoot *root = gtk_widget_get_root(widget);
    if (root && GTK_IS_WINDOW(root)) {
        g_signal_connect_data(root, "close-request", G_CALLBACK(on_window_close_req), c, (GClosureNotify)free, 0);
    } else {
        g_signal_connect(widget, "realize", G_CALLBACK(on_widget_realize_connect_close), c);
    }
}

/* GTK4 GtkDropTarget for drag-and-drop .ipa / photos / media */
static gboolean on_file_drop(GtkDropTarget *target, const GValue *value, double x, double y, gpointer data) {
    (void)target;
    (void)x;
    (void)y;
    FilePickClosure *c = (FilePickClosure *)data;
    if (G_VALUE_HOLDS(value, G_TYPE_FILE)) {
        GFile *file = G_FILE(g_value_get_object(value));
        if (file) {
            char *path = g_file_get_path(file);
            if (path) {
                c->cb(path, c->user_data);
                g_free(path);
                return TRUE;
            }
        }
    }
    return FALSE;
}

void ltg_attach_file_drop(GtkWidget *widget, ltg_file_cb cb, void *user_data) {
    GtkDropTarget *dt = gtk_drop_target_new(G_TYPE_FILE, GDK_ACTION_COPY);
    FilePickClosure *c = (FilePickClosure *)malloc(sizeof(FilePickClosure));
    c->cb = cb;
    c->user_data = user_data;
    g_signal_connect_data(dt, "drop", G_CALLBACK(on_file_drop), c, (GClosureNotify)free, 0);
    gtk_widget_add_controller(widget, GTK_EVENT_CONTROLLER(dt));
}

/* Photorealistic Cairo device stage */
typedef struct {
    cairo_surface_t *grad_surf;
    cairo_surface_t *bezel_surf;
    cairo_surface_t *frame_surf;
    uint8_t *frame_buf;
    int frame_w;
    int frame_h;
    int rot_steps;
    int sleeping;
    int show_bezel;
    int zoom_mode; /* 0 = Fit, 1 = 1:1, 2 = 2x */
    int show_finger_dots;
    int show_gradient;
    int bezel_w;
    int bezel_h;
    int cut_x;
    int cut_y;
    int cut_w;
    int cut_h;
    double last_w;
    double last_h;
    double last_scale;
    ltg_stage_touch_cb touch_cb;
    void *touch_ud;
    double drag_start_x;
    double drag_start_y;
    int drag_alt;
    int touch_active;
    int home_drag;
    double touch_nx;
    double touch_ny;
} DeviceStageState;

static cairo_surface_t *load_image_surface(const char *path) {
    if (!path || !path[0])
        return NULL;
    GdkPixbuf *pb = gdk_pixbuf_new_from_file(path, NULL);
    if (!pb)
        return NULL;
    int w = gdk_pixbuf_get_width(pb);
    int h = gdk_pixbuf_get_height(pb);
    int nchan = gdk_pixbuf_get_n_channels(pb);
    int rs = gdk_pixbuf_get_rowstride(pb);
    const guchar *src = gdk_pixbuf_get_pixels(pb);
    cairo_surface_t *surf = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, w, h);
    cairo_surface_flush(surf);
    unsigned char *dst = cairo_image_surface_get_data(surf);
    int drs = cairo_image_surface_get_stride(surf);
    for (int y = 0; y < h; ++y) {
        const guchar *srow = src + y * rs;
        uint32_t *drow = (uint32_t *)(dst + y * drs);
        for (int x = 0; x < w; ++x) {
            uint8_t r = srow[x * nchan + 0];
            uint8_t g = srow[x * nchan + 1];
            uint8_t b = srow[x * nchan + 2];
            uint8_t a = (nchan >= 4) ? srow[x * nchan + 3] : 255;
            uint32_t pr = (uint32_t)r * a / 255;
            uint32_t pg = (uint32_t)g * a / 255;
            uint32_t pb_ = (uint32_t)b * a / 255;
            drow[x] = ((uint32_t)a << 24) | (pr << 16) | (pg << 8) | pb_;
        }
    }
    cairo_surface_mark_dirty(surf);
    g_object_unref(pb);
    return surf;
}

static void free_stage_state(gpointer data) {
    DeviceStageState *st = (DeviceStageState *)data;
    if (!st)
        return;
    if (st->grad_surf)
        cairo_surface_destroy(st->grad_surf);
    if (st->bezel_surf)
        cairo_surface_destroy(st->bezel_surf);
    if (st->frame_surf)
        cairo_surface_destroy(st->frame_surf);
    free(st->frame_buf);
    free(st);
}

static void draw_finger_dot_at(cairo_t *cr, double cx, double cy, double radius) {
    cairo_save(cr);
    cairo_arc(cr, cx, cy, radius, 0, 2.0 * 3.14159265358979323846);
    cairo_set_source_rgba(cr, 1.0, 1.0, 1.0, 0.50);
    cairo_fill_preserve(cr);
    cairo_set_line_width(cr, fmax(1.5, radius * 0.12));
    cairo_set_source_rgba(cr, 1.0, 1.0, 1.0, 0.85);
    cairo_stroke(cr);
    cairo_restore(cr);
}

static void stage_geometry(const DeviceStageState *st, int use_bezel, double *out_bw, double *out_bh, double *out_sx,
                           double *out_sy, double *out_sw, double *out_sh) {
    if (use_bezel && st->bezel_surf && st->bezel_w > 0 && st->bezel_h > 0) {
        *out_bw = (double)st->bezel_w;
        *out_bh = (double)st->bezel_h;
        *out_sx = (double)st->cut_x;
        *out_sy = (double)st->cut_y;
        *out_sw = (double)st->cut_w;
        *out_sh = (double)st->cut_h;
    } else {
        double fw = (st->frame_w > 0) ? (double)st->frame_w : ((st->cut_w > 0) ? (double)st->cut_w : 320.0);
        double fh = (st->frame_h > 0) ? (double)st->frame_h : ((st->cut_h > 0) ? (double)st->cut_h : 480.0);
        *out_bw = fw;
        *out_bh = fh;
        *out_sx = 0.0;
        *out_sy = 0.0;
        *out_sw = fw;
        *out_sh = fh;
    }
}

static void draw_device_unit(cairo_t *cr, const DeviceStageState *st, int use_bezel, int for_capture) {
    double bw, bh, sx, sy, sw, sh;
    stage_geometry(st, use_bezel, &bw, &bh, &sx, &sy, &sw, &sh);

    if (use_bezel && st->bezel_surf) {
        cairo_set_source_surface(cr, st->bezel_surf, 0, 0);
        cairo_paint_with_alpha(cr, (!for_capture && st->sleeping) ? 0.55 : 1.0);
    } else if (use_bezel) {
        cairo_set_source_rgb(cr, 0.05, 0.05, 0.07);
        cairo_rectangle(cr, 0, 0, bw, bh);
        cairo_fill(cr);
    }

    cairo_save(cr);
    cairo_rectangle(cr, sx, sy, sw, sh);
    cairo_clip(cr);
    cairo_set_source_rgb(cr, 0.0, 0.0, 0.0);
    cairo_paint(cr);
    if (st->frame_surf && st->frame_w > 0 && st->frame_h > 0) {
        cairo_save(cr);
        cairo_translate(cr, sx, sy);
        cairo_scale(cr, sw / st->frame_w, sh / st->frame_h);
        cairo_set_source_surface(cr, st->frame_surf, 0, 0);
        cairo_paint_with_alpha(cr, (!for_capture && st->sleeping) ? 0.45 : 1.0);
        cairo_restore(cr);
    }
    if (st->show_finger_dots && st->touch_active) {
        double r = fmax(10.0, fmin(sw, sh) * 0.045);
        double fx = sx + st->touch_nx * sw;
        double fy = sy + st->touch_ny * sh;
        draw_finger_dot_at(cr, fx, fy, r);
        if (st->drag_alt) {
            double fx2 = sx + (1.0 - st->touch_nx) * sw;
            double fy2 = sy + (1.0 - st->touch_ny) * sh;
            draw_finger_dot_at(cr, fx2, fy2, r);
        }
    }
    cairo_restore(cr);
}

static void draw_rounded_rect_path(cairo_t *cr, double x, double y, double w, double h, double r) {
    double pi = 3.14159265358979323846;
    cairo_new_sub_path(cr);
    cairo_arc(cr, x + w - r, y + r, r, -0.5 * pi, 0.0);
    cairo_arc(cr, x + w - r, y + h - r, r, 0.0, 0.5 * pi);
    cairo_arc(cr, x + r, y + h - r, r, 0.5 * pi, pi);
    cairo_arc(cr, x + r, y + r, r, pi, 1.5 * pi);
    cairo_close_path(cr);
}

static void on_stage_draw(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer data) {
    (void)area;
    DeviceStageState *st = (DeviceStageState *)data;
    if (!st || width <= 0 || height <= 0)
        return;

    AdwStyleManager *sm = adw_style_manager_get_default();
    gboolean is_dark = sm ? adw_style_manager_get_dark(sm) : FALSE;

    /* 1. Clean studio card background by default; optional Classic Gradient Backdrop */
    if (st->show_gradient && st->grad_surf) {
        int gw = cairo_image_surface_get_width(st->grad_surf);
        int gh = cairo_image_surface_get_height(st->grad_surf);
        if (gw > 0 && gh > 0) {
            double sc = fmax((double)width / gw, (double)height / gh);
            double ox = (width - gw * sc) * 0.5;
            double oy = (height - gh * sc) * 0.5;
            cairo_save(cr);
            cairo_translate(cr, ox, oy);
            cairo_scale(cr, sc, sc);
            cairo_set_source_surface(cr, st->grad_surf, 0, 0);
            cairo_paint(cr);
            cairo_restore(cr);
        }
    } else if (is_dark) {
        cairo_set_source_rgb(cr, 0.141, 0.141, 0.145);
        cairo_paint(cr);
    } else {
        cairo_set_source_rgb(cr, 0.980, 0.980, 0.982);
        cairo_paint(cr);
    }

    int rot = ((st->rot_steps % 4) + 4) % 4;
    int use_bezel = st->show_bezel ? 1 : 0;
    double bw, bh, sx, sy, sw, sh;
    stage_geometry(st, use_bezel, &bw, &bh, &sx, &sy, &sw, &sh);

    double pad = use_bezel ? 26.0 : 14.0;
    double avail_w = fmax(32.0, width - pad * 2.0);
    double avail_h = fmax(32.0, height - pad * 2.0);

    double eff_bw = (rot % 2 == 1) ? bh : bw;
    double eff_bh = (rot % 2 == 1) ? bw : bh;
    double fit_scale = fmin(avail_w / eff_bw, avail_h / eff_bh);
    double scale = fit_scale;
    if (st->zoom_mode == 1) {
        double fw = (st->frame_w > 0) ? (double)st->frame_w : sw;
        double native_scale = (sw > 0.0) ? (fw / sw) : 1.0;
        scale = fmin(fit_scale * 1.5, native_scale);
    } else if (st->zoom_mode == 2) {
        double fw = (st->frame_w > 0) ? (double)st->frame_w : sw;
        double native_scale = (sw > 0.0) ? (2.0 * fw / sw) : 2.0;
        scale = fmin(fit_scale * 2.25, native_scale);
    }

    st->last_w = (double)width;
    st->last_h = (double)height;
    st->last_scale = scale;

    cairo_save(cr);
    cairo_translate(cr, width * 0.5, height * 0.5);
    if (rot != 0)
        cairo_rotate(cr, rot * (3.14159265358979323846 * 0.5));
    cairo_scale(cr, scale, scale);
    cairo_translate(cr, -bw * 0.5, -bh * 0.5);

    /* Soft layered drop shadow behind device frame */
    if (!st->show_gradient) {
        double r = use_bezel ? (bw * 0.14) : 8.0;
        for (int i = 4; i >= 1; --i) {
            double spread = (double)i * (3.0 / fmax(0.25, scale));
            double oy = (double)i * (1.6 / fmax(0.25, scale));
            double alpha = (is_dark ? 0.09 : 0.045) * (5 - i) / 4.0;
            cairo_save(cr);
            draw_rounded_rect_path(cr, -spread, -spread + oy, bw + spread * 2.0, bh + spread * 2.0, r + spread);
            cairo_set_source_rgba(cr, 0.0, 0.0, 0.0, alpha);
            cairo_fill(cr);
            cairo_restore(cr);
        }
    }

    draw_device_unit(cr, st, use_bezel, 0);
    cairo_restore(cr);

    /* 4. Sleep overlay ("Z z z") */
    if (st->sleeping) {
        cairo_save(cr);
        cairo_select_font_face(cr, "Sans", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_BOLD);
        cairo_set_font_size(cr, 26.0);
        cairo_set_source_rgba(cr, 1.0, 1.0, 1.0, 0.92);
        cairo_move_to(cr, width * 0.5 - 28.0, height * 0.5);
        cairo_show_text(cr, "Z z z");
        cairo_restore(cr);
    }
}

static void stage_emit_touch(GtkWidget *widget, DeviceStageState *st, int phase, double wx, double wy) {
    if (!st || !st->touch_cb || st->last_scale <= 0.0001 || st->last_w <= 1.0 || st->last_h <= 1.0)
        return;

    int rot = ((st->rot_steps % 4) + 4) % 4;
    int use_bezel = st->show_bezel ? 1 : 0;
    double bw, bh, sx, sy, sw, sh;
    stage_geometry(st, use_bezel, &bw, &bh, &sx, &sy, &sw, &sh);
    if (sw <= 1.0 || sh <= 1.0)
        return;

    double dx = wx - st->last_w * 0.5;
    double dy = wy - st->last_h * 0.5;
    double ux = dx, uy = dy;
    if (rot == 1) {
        ux = dy;
        uy = -dx;
    } else if (rot == 2) {
        ux = -dx;
        uy = -dy;
    } else if (rot == 3) {
        ux = -dy;
        uy = dx;
    }
    double bx = ux / st->last_scale + bw * 0.5;
    double by = uy / st->last_scale + bh * 0.5;

    if (phase == 0) {
        st->home_drag = 0;
        st->touch_active = 0;
        if (use_bezel && by > sy + sh && by <= bh && fabs(bx - bw * 0.5) <= sw * 0.22) {
            st->home_drag = 1;
            st->touch_cb(99, 0, 0.5, 0.5, st->touch_ud);
            return;
        }
        if (bx < sx || bx > sx + sw || by < sy || by > sy + sh) {
            return;
        }
        st->touch_active = 1;
    } else {
        if (st->home_drag || !st->touch_active) {
            if (phase == 2) {
                st->home_drag = 0;
                st->touch_active = 0;
            }
            return;
        }
    }

    double nx = (bx - sx) / sw;
    double ny = (by - sy) / sh;
    if (nx < 0.0)
        nx = 0.0;
    if (nx > 1.0)
        nx = 1.0;
    if (ny < 0.0)
        ny = 0.0;
    if (ny > 1.0)
        ny = 1.0;
    st->touch_nx = nx;
    st->touch_ny = ny;
    if (phase == 2)
        st->touch_active = 0;
    if (st->show_finger_dots && widget)
        gtk_widget_queue_draw(widget);
    st->touch_cb(phase, st->drag_alt, nx, ny, st->touch_ud);
}

static void on_stage_drag_begin(GtkGestureDrag *g, gdouble x, gdouble y, gpointer data) {
    DeviceStageState *st = (DeviceStageState *)data;
    GtkWidget *w = gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(g));
    if (w)
        gtk_widget_grab_focus(w);
    st->drag_start_x = x;
    st->drag_start_y = y;
    GdkModifierType mods = gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(g));
    st->drag_alt = (mods & GDK_ALT_MASK) ? 1 : 0;
    stage_emit_touch(w, st, 0, x, y);
}

static void on_stage_drag_update(GtkGestureDrag *g, gdouble ox, gdouble oy, gpointer data) {
    DeviceStageState *st = (DeviceStageState *)data;
    GtkWidget *w = gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(g));
    stage_emit_touch(w, st, 1, st->drag_start_x + ox, st->drag_start_y + oy);
}

static void on_stage_drag_end(GtkGestureDrag *g, gdouble ox, gdouble oy, gpointer data) {
    DeviceStageState *st = (DeviceStageState *)data;
    GtkWidget *w = gtk_event_controller_get_widget(GTK_EVENT_CONTROLLER(g));
    stage_emit_touch(w, st, 2, st->drag_start_x + ox, st->drag_start_y + oy);
    st->drag_alt = 0;
}

void ltg_detach_from_parent(GtkWidget *widget) {
    if (!widget)
        return;
    GtkWidget *parent = gtk_widget_get_parent(widget);
    if (!parent)
        return;
    if (GTK_IS_BOX(parent)) {
        gtk_box_remove(GTK_BOX(parent), widget);
    } else if (GTK_IS_VIEWPORT(parent)) {
        if (gtk_viewport_get_child(GTK_VIEWPORT(parent)) == widget)
            gtk_viewport_set_child(GTK_VIEWPORT(parent), NULL);
    } else if (GTK_IS_SCROLLED_WINDOW(parent)) {
        if (gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(parent)) == widget)
            gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(parent), NULL);
    } else if (GTK_IS_OVERLAY(parent)) {
        if (gtk_overlay_get_child(GTK_OVERLAY(parent)) == widget)
            gtk_overlay_set_child(GTK_OVERLAY(parent), NULL);
        else
            gtk_overlay_remove_overlay(GTK_OVERLAY(parent), widget);
    } else {
        gtk_widget_unparent(widget);
    }
}

GtkWidget *ltg_make_device_stage(void) {
    GtkWidget *da = gtk_drawing_area_new();
    gtk_widget_set_hexpand(da, TRUE);
    gtk_widget_set_vexpand(da, TRUE);
    gtk_widget_set_focusable(da, TRUE);
    DeviceStageState *st = (DeviceStageState *)calloc(1, sizeof(DeviceStageState));
    st->show_bezel = 1;
    st->zoom_mode = 0;
    st->show_finger_dots = 0;
    g_object_set_data_full(G_OBJECT(da), "ltg-stage", st, free_stage_state);
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(da), on_stage_draw, st, NULL);

    GtkGesture *drag = gtk_gesture_drag_new();
    g_signal_connect(drag, "drag-begin", G_CALLBACK(on_stage_drag_begin), st);
    g_signal_connect(drag, "drag-update", G_CALLBACK(on_stage_drag_update), st);
    g_signal_connect(drag, "drag-end", G_CALLBACK(on_stage_drag_end), st);
    gtk_widget_add_controller(da, GTK_EVENT_CONTROLLER(drag));
    return da;
}

void ltg_stage_set_gradient(GtkWidget *stage, const char *path) {
    DeviceStageState *st = (DeviceStageState *)g_object_get_data(G_OBJECT(stage), "ltg-stage");
    if (!st)
        return;
    if (st->grad_surf)
        cairo_surface_destroy(st->grad_surf);
    st->grad_surf = load_image_surface(path);
    gtk_widget_queue_draw(stage);
}

void ltg_stage_set_bezel(GtkWidget *stage, const char *path, int img_w, int img_h, int cut_x, int cut_y, int cut_w,
                         int cut_h) {
    DeviceStageState *st = (DeviceStageState *)g_object_get_data(G_OBJECT(stage), "ltg-stage");
    if (!st)
        return;
    if (st->bezel_surf)
        cairo_surface_destroy(st->bezel_surf);
    st->bezel_surf = load_image_surface(path);
    st->bezel_w = img_w;
    st->bezel_h = img_h;
    st->cut_x = cut_x;
    st->cut_y = cut_y;
    st->cut_w = cut_w;
    st->cut_h = cut_h;
    gtk_widget_queue_draw(stage);
}

void ltg_stage_set_options(GtkWidget *stage, int show_bezel, int zoom_mode, int show_finger_dots, int show_gradient) {
    DeviceStageState *st = (DeviceStageState *)g_object_get_data(G_OBJECT(stage), "ltg-stage");
    if (!st)
        return;
    st->show_bezel = show_bezel ? 1 : 0;
    st->zoom_mode = zoom_mode;
    st->show_finger_dots = show_finger_dots ? 1 : 0;
    st->show_gradient = show_gradient ? 1 : 0;
    gtk_widget_queue_draw(stage);
}

void ltg_stage_set_frame(GtkWidget *stage, const uint8_t *bgra, int width, int height, int rot_steps, int sleeping) {
    DeviceStageState *st = (DeviceStageState *)g_object_get_data(G_OBJECT(stage), "ltg-stage");
    if (!st)
        return;
    st->rot_steps = rot_steps;
    st->sleeping = sleeping;
    if (bgra && width > 0 && height > 0) {
        if (st->frame_surf) {
            cairo_surface_destroy(st->frame_surf);
            st->frame_surf = NULL;
        }
        st->frame_w = width;
        st->frame_h = height;
        cairo_surface_t *surf = cairo_image_surface_create(CAIRO_FORMAT_RGB24, width, height);
        cairo_surface_flush(surf);
        unsigned char *dst = cairo_image_surface_get_data(surf);
        int dst_stride = cairo_image_surface_get_stride(surf);
        size_t row_bytes = (size_t)width * 4;
        if (dst) {
            for (int y = 0; y < height; ++y) {
                memcpy(dst + (size_t)y * (size_t)dst_stride, bgra + (size_t)y * row_bytes, row_bytes);
            }
        }
        cairo_surface_mark_dirty(surf);
        st->frame_surf = surf;
    }
    gtk_widget_queue_draw(stage);
}

int ltg_stage_capture_bgra(GtkWidget *stage, int include_bezel, uint8_t **out_bgra, int *out_w, int *out_h) {
    if (!stage || !out_bgra || !out_w || !out_h)
        return 0;
    DeviceStageState *st = (DeviceStageState *)g_object_get_data(G_OBJECT(stage), "ltg-stage");
    if (!st || !st->frame_surf || st->frame_w <= 0 || st->frame_h <= 0)
        return 0;

    int rot = ((st->rot_steps % 4) + 4) % 4;
    int use_bezel = (include_bezel && st->show_bezel && st->bezel_surf) ? 1 : 0;
    double bw, bh, sx, sy, sw, sh;
    stage_geometry(st, use_bezel, &bw, &bh, &sx, &sy, &sw, &sh);

    int cw = (int)((rot % 2 == 1) ? bh : bw);
    int ch = (int)((rot % 2 == 1) ? bw : bh);
    if (cw <= 0 || ch <= 0)
        return 0;

    /* Ensure even dimensions for H.264 / MP4 compatibility when recording */
    int aw = (cw + 1) & ~1;
    int ah = (ch + 1) & ~1;

    cairo_surface_t *surf = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, aw, ah);
    cairo_t *cr = cairo_create(surf);
    cairo_set_source_rgba(cr, 0.0, 0.0, 0.0, use_bezel ? 0.0 : 1.0);
    cairo_paint(cr);

    cairo_translate(cr, aw * 0.5, ah * 0.5);
    if (rot != 0)
        cairo_rotate(cr, rot * (3.14159265358979323846 * 0.5));
    cairo_translate(cr, -bw * 0.5, -bh * 0.5);
    draw_device_unit(cr, st, use_bezel, 1);
    cairo_destroy(cr);
    cairo_surface_flush(surf);

    size_t out_stride = (size_t)aw * 4;
    size_t total = out_stride * (size_t)ah;
    uint8_t *buf = (uint8_t *)malloc(total);
    if (!buf) {
        cairo_surface_destroy(surf);
        return 0;
    }
    int src_stride = cairo_image_surface_get_stride(surf);
    const unsigned char *src = cairo_image_surface_get_data(surf);
    for (int y = 0; y < ah; ++y) {
        memcpy(buf + (size_t)y * out_stride, src + (size_t)y * src_stride, out_stride);
    }
    cairo_surface_destroy(surf);
    *out_bgra = buf;
    *out_w = aw;
    *out_h = ah;
    return 1;
}

void ltg_free_buffer(void *ptr) { free(ptr); }

void ltg_stage_attach_touch(GtkWidget *stage, ltg_stage_touch_cb cb, void *user_data) {
    DeviceStageState *st = (DeviceStageState *)g_object_get_data(G_OBJECT(stage), "ltg-stage");
    if (!st)
        return;
    st->touch_cb = cb;
    st->touch_ud = user_data;
}

void ltg_set_app_icon_theme_dir(const char *dir, const char *icon_name) {
    GdkDisplay *display = gdk_display_get_default();
    if (display && dir && dir[0]) {
        GtkIconTheme *theme = gtk_icon_theme_get_for_display(display);
        if (theme)
            gtk_icon_theme_add_search_path(theme, dir);
    }
    if (icon_name && icon_name[0])
        gtk_window_set_default_icon_name(icon_name);
}

GtkWidget *ltg_make_vbox(int spacing, int pad_h, int pad_v) {
    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, spacing);
    gtk_widget_set_hexpand(box, TRUE);
    if (pad_h > 0) {
        gtk_widget_set_margin_start(box, pad_h);
        gtk_widget_set_margin_end(box, pad_h);
    }
    if (pad_v > 0) {
        gtk_widget_set_margin_top(box, pad_v);
        gtk_widget_set_margin_bottom(box, pad_v);
    }
    return box;
}

void ltg_box_append(GtkWidget *box, GtkWidget *child) {
    if (box && child)
        gtk_box_append(GTK_BOX(box), child);
}

GtkWidget *ltg_make_sidebar_row(const char *icon_path, const char *symbolic_name, const char *title,
                                const char *tooltip, int selected, int running, ltg_clicked_cb cb, void *user_data) {
    GtkWidget *btn = gtk_button_new();
    gtk_widget_add_css_class(btn, "flat");
    gtk_widget_add_css_class(btn, "ltg-nav-row");
    if (selected)
        gtk_widget_add_css_class(btn, "ltg-nav-selected");
    gtk_widget_set_size_request(btn, 244, 36);
    gtk_widget_set_hexpand(btn, TRUE);
    if (tooltip && tooltip[0])
        gtk_widget_set_tooltip_text(btn, tooltip);

    GtkWidget *hbox = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    gtk_widget_set_margin_start(hbox, 6);
    gtk_widget_set_margin_end(hbox, 6);

    GtkWidget *img = NULL;
    if (icon_path && icon_path[0]) {
        GFile *gf = g_file_new_for_path(icon_path);
        GdkTexture *tex = gdk_texture_new_from_file(gf, NULL);
        g_object_unref(gf);
        if (tex) {
            img = gtk_image_new_from_paintable(GDK_PAINTABLE(tex));
            g_object_unref(tex);
        }
    }
    if (!img) {
        img = gtk_image_new_from_icon_name((symbolic_name && symbolic_name[0]) ? symbolic_name : "phone-symbolic");
    }
    gtk_image_set_pixel_size(GTK_IMAGE(img), 18);
    gtk_widget_set_valign(img, GTK_ALIGN_CENTER);
    gtk_box_append(GTK_BOX(hbox), img);

    GtkWidget *lbl = gtk_label_new(title ? title : "");
    gtk_label_set_xalign(GTK_LABEL(lbl), 0.0f);
    gtk_label_set_wrap(GTK_LABEL(lbl), FALSE);
    gtk_label_set_ellipsize(GTK_LABEL(lbl), PANGO_ELLIPSIZE_END);
    gtk_widget_set_hexpand(lbl, TRUE);
    gtk_widget_set_valign(lbl, GTK_ALIGN_CENTER);
    gtk_box_append(GTK_BOX(hbox), lbl);

    if (running) {
        GtkWidget *dot = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
        gtk_widget_set_size_request(dot, 7, 7);
        gtk_widget_set_valign(dot, GTK_ALIGN_CENTER);
        gtk_widget_add_css_class(dot, "ltg-running-dot");
        gtk_box_append(GTK_BOX(hbox), dot);
    }

    gtk_button_set_child(GTK_BUTTON(btn), hbox);
    if (cb)
        ltg_connect_clicked(btn, cb, user_data);
    return btn;
}

typedef struct {
    ltg_clicked_cb on_select;
    void *select_ud;
    ltg_clicked_cb on_activate;
    void *activate_ud;
} AppRowClickClosure;

static void on_app_row_pressed(GtkGestureClick *gesture, gint n_press, gdouble x, gdouble y, gpointer data) {
    (void)gesture;
    (void)x;
    (void)y;
    AppRowClickClosure *c = (AppRowClickClosure *)data;
    if (n_press == 1 && c->on_select) {
        c->on_select(c->select_ud);
    } else if (n_press == 2 && c->on_activate) {
        c->on_activate(c->activate_ud);
    }
}

GtkWidget *ltg_make_app_row(const char *icon_path, const char *title, const char *subtitle, int selected, int dimmed,
                            const char *action_label, int action_enabled, ltg_clicked_cb on_select, void *select_ud,
                            ltg_clicked_cb on_activate, void *activate_ud, ltg_clicked_cb on_action, void *action_ud) {
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
    gtk_widget_add_css_class(row, "ltg-app-row");
    if (selected)
        gtk_widget_add_css_class(row, "ltg-app-selected");
    gtk_widget_set_hexpand(row, TRUE);

    /* 36x36 rounded-square app icon well */
    GtkWidget *well = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_add_css_class(well, "ltg-app-icon-well");
    gtk_widget_set_overflow(well, GTK_OVERFLOW_HIDDEN);
    gtk_widget_set_size_request(well, 36, 36);
    gtk_widget_set_hexpand(well, FALSE);
    gtk_widget_set_halign(well, GTK_ALIGN_START);
    gtk_widget_set_valign(well, GTK_ALIGN_CENTER);
    if (dimmed)
        gtk_widget_set_opacity(well, 0.55);

    int loaded = 0;
    if (icon_path && icon_path[0]) {
        GdkPixbuf *pb = gdk_pixbuf_new_from_file_at_scale(icon_path, 36, 36, FALSE, NULL);
        if (pb) {
            int pw = gdk_pixbuf_get_width(pb);
            int ph = gdk_pixbuf_get_height(pb);
            int stride = gdk_pixbuf_get_rowstride(pb);
            gboolean has_alpha = gdk_pixbuf_get_has_alpha(pb);
            GBytes *bytes = g_bytes_new(gdk_pixbuf_get_pixels(pb), (gsize)stride * (gsize)ph);
            GdkTexture *tex = gdk_memory_texture_new(pw, ph, has_alpha ? GDK_MEMORY_R8G8B8A8 : GDK_MEMORY_R8G8B8, bytes,
                                                     (gsize)stride);
            g_bytes_unref(bytes);
            g_object_unref(pb);
            if (tex) {
                GtkWidget *img = gtk_image_new_from_paintable(GDK_PAINTABLE(tex));
                g_object_unref(tex);
                gtk_image_set_pixel_size(GTK_IMAGE(img), 36);
                gtk_widget_set_size_request(img, 36, 36);
                gtk_box_append(GTK_BOX(well), img);
                loaded = 1;
            }
        }
    }
    if (!loaded) {
        GtkWidget *fallback = gtk_image_new_from_icon_name("application-x-executable-symbolic");
        gtk_image_set_pixel_size(GTK_IMAGE(fallback), 18);
        gtk_widget_set_halign(fallback, GTK_ALIGN_CENTER);
        gtk_widget_set_valign(fallback, GTK_ALIGN_CENTER);
        gtk_widget_set_hexpand(fallback, TRUE);
        gtk_widget_set_vexpand(fallback, TRUE);
        gtk_widget_add_css_class(fallback, "dim-label");
        gtk_box_append(GTK_BOX(well), fallback);
    }
    gtk_box_append(GTK_BOX(row), well);

    /* 2-line title + version/size subtitle */
    GtkWidget *vbox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 1);
    gtk_widget_set_valign(vbox, GTK_ALIGN_CENTER);
    gtk_widget_set_hexpand(vbox, TRUE);

    GtkWidget *t_lbl = gtk_label_new(title ? title : "");
    gtk_label_set_xalign(GTK_LABEL(t_lbl), 0.0f);
    gtk_label_set_wrap(GTK_LABEL(t_lbl), FALSE);
    gtk_label_set_ellipsize(GTK_LABEL(t_lbl), PANGO_ELLIPSIZE_END);
    if (dimmed)
        gtk_widget_add_css_class(t_lbl, "dim-label");
    gtk_box_append(GTK_BOX(vbox), t_lbl);

    if (subtitle && subtitle[0]) {
        GtkWidget *s_lbl = gtk_label_new(subtitle);
        gtk_label_set_xalign(GTK_LABEL(s_lbl), 0.0f);
        gtk_label_set_wrap(GTK_LABEL(s_lbl), FALSE);
        gtk_label_set_ellipsize(GTK_LABEL(s_lbl), PANGO_ELLIPSIZE_END);
        gtk_widget_add_css_class(s_lbl, "dim-label");
        gtk_widget_add_css_class(s_lbl, "caption");
        gtk_box_append(GTK_BOX(vbox), s_lbl);
    }
    gtk_box_append(GTK_BOX(row), vbox);

    if (action_label && action_label[0]) {
        GtkWidget *act = gtk_button_new_with_label(action_label);
        gtk_widget_add_css_class(act, "ltg-store-btn");
        gtk_widget_set_valign(act, GTK_ALIGN_CENTER);
        gtk_widget_set_sensitive(act, action_enabled ? TRUE : FALSE);
        if (on_action)
            ltg_connect_clicked(act, on_action, action_ud);
        gtk_box_append(GTK_BOX(row), act);
    }

    if (on_select || on_activate) {
        GtkGesture *click = gtk_gesture_click_new();
        AppRowClickClosure *c = (AppRowClickClosure *)malloc(sizeof(AppRowClickClosure));
        c->on_select = on_select;
        c->select_ud = select_ud;
        c->on_activate = on_activate;
        c->activate_ud = activate_ud;
        g_signal_connect_data(click, "pressed", G_CALLBACK(on_app_row_pressed), c, (GClosureNotify)free, 0);
        gtk_widget_add_controller(row, GTK_EVENT_CONTROLLER(click));
    }

    return row;
}

static void on_search_changed(GtkSearchEntry *entry, gpointer data) {
    StrClosure *c = (StrClosure *)data;
    const char *txt = gtk_editable_get_text(GTK_EDITABLE(entry));
    c->cb(txt ? txt : "", c->user_data);
}

static void on_search_activate(GtkSearchEntry *entry, gpointer data) {
    StrClosure *c = (StrClosure *)data;
    const char *txt = gtk_editable_get_text(GTK_EDITABLE(entry));
    c->cb(txt ? txt : "", c->user_data);
}

GtkWidget *ltg_make_search_entry(const char *placeholder, const char *initial_text, ltg_str_cb on_changed,
                                 void *changed_ud, ltg_str_cb on_activate, void *activate_ud) {
    GtkWidget *se = gtk_search_entry_new();
    gtk_widget_set_hexpand(se, TRUE);
    if (placeholder && placeholder[0])
        gtk_search_entry_set_placeholder_text(GTK_SEARCH_ENTRY(se), placeholder);
    if (initial_text && initial_text[0])
        gtk_editable_set_text(GTK_EDITABLE(se), initial_text);
    if (on_changed) {
        StrClosure *c = (StrClosure *)malloc(sizeof(StrClosure));
        c->cb = on_changed;
        c->user_data = changed_ud;
        g_signal_connect_data(se, "search-changed", G_CALLBACK(on_search_changed), c, (GClosureNotify)free, 0);
    }
    if (on_activate) {
        StrClosure *c = (StrClosure *)malloc(sizeof(StrClosure));
        c->cb = on_activate;
        c->user_data = activate_ud;
        g_signal_connect_data(se, "activate", G_CALLBACK(on_search_activate), c, (GClosureNotify)free, 0);
    }
    return se;
}

typedef struct {
    GtkWidget *label;
    GtkWidget *bar;
} PrepBarState;

GtkWidget *ltg_make_prep_bar(ltg_clicked_cb on_cancel, void *cancel_ud) {
    GtkWidget *outer = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
    gtk_widget_set_halign(outer, GTK_ALIGN_CENTER);
    gtk_widget_set_margin_top(outer, 8);
    gtk_widget_set_margin_bottom(outer, 10);
    gtk_widget_set_margin_start(outer, 16);
    gtk_widget_set_margin_end(outer, 16);

    GtkWidget *vbox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
    gtk_widget_set_size_request(vbox, 280, -1);
    gtk_widget_set_valign(vbox, GTK_ALIGN_CENTER);

    GtkWidget *lbl = gtk_label_new("Connecting to firmware server…");
    gtk_label_set_xalign(GTK_LABEL(lbl), 0.0f);
    gtk_label_set_ellipsize(GTK_LABEL(lbl), PANGO_ELLIPSIZE_END);
    gtk_widget_add_css_class(lbl, "dim-label");
    gtk_widget_add_css_class(lbl, "caption");
    gtk_box_append(GTK_BOX(vbox), lbl);

    GtkWidget *pb = gtk_progress_bar_new();
    gtk_progress_bar_set_pulse_step(GTK_PROGRESS_BAR(pb), 0.07);
    gtk_box_append(GTK_BOX(vbox), pb);
    gtk_box_append(GTK_BOX(outer), vbox);

    GtkWidget *cancel_btn = gtk_button_new_with_label("Cancel");
    gtk_widget_set_valign(cancel_btn, GTK_ALIGN_CENTER);
    if (on_cancel)
        ltg_connect_clicked(cancel_btn, on_cancel, cancel_ud);
    gtk_box_append(GTK_BOX(outer), cancel_btn);

    PrepBarState *st = (PrepBarState *)malloc(sizeof(PrepBarState));
    st->label = lbl;
    st->bar = pb;
    g_object_set_data_full(G_OBJECT(outer), "ltg-prep-state", st, free);
    return outer;
}

void ltg_update_prep_bar(GtkWidget *box, const char *phase_text, double fraction, int indeterminate, int pulse_now) {
    if (!box)
        return;
    PrepBarState *st = (PrepBarState *)g_object_get_data(G_OBJECT(box), "ltg-prep-state");
    if (!st)
        return;
    const char *want = (phase_text && phase_text[0]) ? phase_text : "Preparing…";
    const char *cur = gtk_label_get_text(GTK_LABEL(st->label));
    if (!cur || strcmp(cur, want) != 0) {
        gtk_label_set_text(GTK_LABEL(st->label), want);
    }
    if (indeterminate) {
        if (pulse_now)
            gtk_progress_bar_pulse(GTK_PROGRESS_BAR(st->bar));
    } else {
        double clamped = fraction < 0.0 ? 0.0 : (fraction > 1.0 ? 1.0 : fraction);
        if (fabs(gtk_progress_bar_get_fraction(GTK_PROGRESS_BAR(st->bar)) - clamped) > 0.0005) {
            gtk_progress_bar_set_fraction(GTK_PROGRESS_BAR(st->bar), clamped);
        }
    }
}
#endif
