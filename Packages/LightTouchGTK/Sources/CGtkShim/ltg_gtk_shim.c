#include "ltg_gtk_shim.h"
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

static GdkTexture *texture_from_bgra(const uint8_t *bgra, int width, int height) {
    size_t stride = (size_t)width * 4;
    size_t size = stride * (size_t)height;
    GBytes *bytes = g_bytes_new(bgra, size);
    GdkTexture *tex = gdk_memory_texture_new(width, height, GDK_MEMORY_B8G8R8X8, bytes, stride);
    g_bytes_unref(bytes);
    return tex;
}

GtkWidget *ltg_make_picture_from_bgra(const uint8_t *bgra, int width, int height) {
    GdkTexture *tex = texture_from_bgra(bgra, width, height);
    GtkWidget *pic = gtk_picture_new_for_paintable(GDK_PAINTABLE(tex));
    g_object_unref(tex);
    gtk_picture_set_content_fit(GTK_PICTURE(pic), GTK_CONTENT_FIT_CONTAIN);
    return pic;
}

void ltg_picture_set_bgra(GtkWidget *picture, const uint8_t *bgra, int width, int height) {
    GdkTexture *tex = texture_from_bgra(bgra, width, height);
    gtk_picture_set_paintable(GTK_PICTURE(picture), GDK_PAINTABLE(tex));
    g_object_unref(tex);
}

void ltg_header_bar_set_title(AdwHeaderBar *bar, const char *title, const char *subtitle) {
    GtkWidget *tw = adw_window_title_new(title, subtitle);
    adw_header_bar_set_title_widget(bar, tw);
}

void ltg_add_css_class(GtkWidget *widget, const char *cls) { gtk_widget_add_css_class(widget, cls); }

void ltg_window_set_content(AdwApplicationWindow *win, GtkWidget *content) {
    adw_application_window_set_content(win, content);
}

int ltg_save_widget_png(GtkWidget *widget, const char *path) {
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
