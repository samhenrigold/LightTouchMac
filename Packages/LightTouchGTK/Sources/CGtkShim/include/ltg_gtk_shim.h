#ifndef LTG_GTK_SHIM_H
#define LTG_GTK_SHIM_H

#include <adwaita.h>
#include <gtk/gtk.h>
#include <stdint.h>

typedef void (*ltg_activate_cb)(GtkApplication *app, void *user_data);
typedef void (*ltg_clicked_cb)(void *user_data);
typedef void (*ltg_idle_cb)(void *user_data);
typedef int (*ltg_timer_cb)(void *user_data);
/* phase: 0 = down, 1 = move, 2 = up; x, y in widget pixels; w, h = widget size */
typedef void (*ltg_touch_cb)(int phase, double x, double y, double w, double h, void *user_data);

void ltg_connect_activate(GtkApplication *app, ltg_activate_cb cb, void *user_data);
void ltg_connect_clicked(GtkWidget *button, ltg_clicked_cb cb, void *user_data);
void ltg_schedule_idle(ltg_idle_cb cb, void *user_data);
unsigned int ltg_add_timer_ms(unsigned int interval_ms, ltg_timer_cb cb, void *user_data);
void ltg_attach_touch(GtkWidget *widget, ltg_touch_cb cb, void *user_data);
GtkWidget *ltg_make_picture_from_bgra(const uint8_t *bgra, int width, int height);
void ltg_picture_set_bgra(GtkWidget *picture, const uint8_t *bgra, int width, int height);
void ltg_header_bar_set_title(AdwHeaderBar *bar, const char *title, const char *subtitle);
void ltg_add_css_class(GtkWidget *widget, const char *cls);
void ltg_window_set_content(AdwApplicationWindow *win, GtkWidget *content);
int ltg_save_widget_png(GtkWidget *widget, const char *path);

#endif
